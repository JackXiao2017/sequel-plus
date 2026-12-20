#import "SPSyncFakeServer.h"

@implementation SPSyncFakeServer
{
	NSLock *_lock;
	NSMutableDictionary<NSString *, NSDictionary *> *_invitations; // email → code
	NSMutableDictionary<NSString *, NSMutableDictionary *> *_accounts; // email → authKey, kdf, wrappedVaultKey
	NSMutableDictionary<NSString *, NSMutableDictionary *> *_devices; // deviceId → name, email, gen, createdAt
	NSMutableDictionary<NSString *, NSString *> *_accessTokens;  // token → deviceId (valid)
	NSMutableDictionary<NSString *, NSString *> *_refreshTokens; // token → deviceId (current)
	NSMutableDictionary<NSString *, NSString *> *_usedRefreshTokens;
	NSMutableDictionary<NSString *, NSMutableDictionary *> *_items;
	NSMutableArray<NSString *> *_log;
	NSMutableArray<NSURLRequest *> *_requests;
	NSDictionary *_nextFailure;
	long long _accountVersion;
	NSInteger _generation;
	NSInteger _counter;
}

- (instancetype)init
{
	if ((self = [super init])) {
		_lock = [[NSLock alloc] init];
		_invitations = [NSMutableDictionary dictionary];
		_accounts = [NSMutableDictionary dictionary];
		_devices = [NSMutableDictionary dictionary];
		_accessTokens = [NSMutableDictionary dictionary];
		_refreshTokens = [NSMutableDictionary dictionary];
		_usedRefreshTokens = [NSMutableDictionary dictionary];
		_items = [NSMutableDictionary dictionary];
		_log = [NSMutableArray array];
		_requests = [NSMutableArray array];
		_generation = 1;
	}
	return self;
}

#pragma mark - Test controls

- (SPSyncTransport)transport
{
	return [^(NSURLRequest *request, void (^completion)(NSHTTPURLResponse *, NSData *, NSError *)) {
		[self handle:request completion:completion];
	} copy];
}

- (void)inviteEmail:(NSString *)email code:(NSString *)code
{
	[_lock lock]; _invitations[[self normalized:email]] = @{@"code": code}; [_lock unlock];
}

- (void)expireAccessTokens
{
	[_lock lock]; [_accessTokens removeAllObjects]; [_lock unlock];
}

- (void)revokeAllDevices
{
	[_lock lock];
	[_devices removeAllObjects]; [_accessTokens removeAllObjects]; [_refreshTokens removeAllObjects];
	[_lock unlock];
}

- (void)resetVault
{
	[_lock lock]; [_items removeAllObjects]; _generation++; _accountVersion = 0; [_lock unlock];
}

- (void)failNextRequestWithStatus:(NSInteger)status error:(NSString *)error message:(NSString *)message
{
	[_lock lock]; _nextFailure = @{@"status": @(status), @"error": error, @"message": message ?: @""}; [_lock unlock];
}

- (NSArray *)requestLog { [_lock lock]; NSArray *a = [_log copy]; [_lock unlock]; return a; }
- (NSArray *)requests { [_lock lock]; NSArray *a = [_requests copy]; [_lock unlock]; return a; }
- (NSDictionary *)itemsByID { [_lock lock]; NSDictionary *d = [[NSDictionary alloc] initWithDictionary:_items copyItems:YES]; [_lock unlock]; return d; }
- (long long)accountVersion { [_lock lock]; long long v = _accountVersion; [_lock unlock]; return v; }
- (NSInteger)vaultGeneration { [_lock lock]; NSInteger g = _generation; [_lock unlock]; return g; }

#pragma mark - Routing

- (NSString *)normalized:(NSString *)email
{
	return [[email stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
}

- (NSString *)newToken:(NSString *)prefix { return [NSString stringWithFormat:@"%@-%ld-%@", prefix, (long)++_counter, [[NSUUID UUID] UUIDString]]; }

typedef struct { NSInteger status; id body; } SPFakeReply;

static SPFakeReply reply(NSInteger status, id body) { SPFakeReply r = {status, body}; return r; }
static SPFakeReply fail(NSInteger status, NSString *code, NSString *message) { return reply(status, @{@"error": code, @"message": message}); }

- (void)handle:(NSURLRequest *)request completion:(void (^)(NSHTTPURLResponse *, NSData *, NSError *))completion
{
	[_lock lock];
	[_requests addObject:request];
	[_log addObject:[NSString stringWithFormat:@"%@ %@", request.HTTPMethod, request.URL.path]];
	SPFakeReply r;
	if (_nextFailure) {
		r = fail([_nextFailure[@"status"] integerValue], _nextFailure[@"error"], _nextFailure[@"message"]);
		_nextFailure = nil;
	} else {
		r = [self route:request];
	}
	[_lock unlock];

	NSData *data = nil;
	NSMutableDictionary *headers = [NSMutableDictionary dictionary];
	if (r.body) {
		data = [NSJSONSerialization dataWithJSONObject:r.body options:0 error:NULL];
		headers[@"Content-Type"] = @"application/json";
	}
	NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:request.URL statusCode:r.status HTTPVersion:@"HTTP/1.1" headerFields:headers];
	completion(response, data, nil);
}

- (NSString *)deviceForRequest:(NSURLRequest *)request
{
	NSString *auth = [request valueForHTTPHeaderField:@"Authorization"];
	if (![auth hasPrefix:@"Bearer "]) return nil;
	NSString *deviceID = _accessTokens[[auth substringFromIndex:7]];
	return deviceID && _devices[deviceID] ? deviceID : nil;
}

- (NSDictionary *)itemView:(NSString *)itemID
{
	NSDictionary *i = _items[itemID];
	return @{@"id": itemID, @"kind": i[@"kind"], @"version": i[@"version"], @"deleted": i[@"deleted"], @"ciphertext": i[@"ciphertext"], @"updatedAt": i[@"updatedAt"]};
}

- (SPFakeReply)route:(NSURLRequest *)request
{
	NSString *method = request.HTTPMethod, *path = request.URL.path;
	NSDictionary *body = request.HTTPBody ? [NSJSONSerialization JSONObjectWithData:request.HTTPBody options:0 error:NULL] : nil;
	if (![body isKindOfClass:[NSDictionary class]]) body = @{};

	if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/v1/accounts"]) {
		NSString *email = [self normalized:body[@"email"] ?: @""];
		if (!_invitations[email]) return fail(403, @"not-invited", @"This email hasn't been invited to the sync service.");
		if (![_invitations[email][@"code"] isEqualToString:body[@"invitationCode"] ?: @""]) return fail(400, @"invalid-code", @"That invitation code isn't valid.");
		if (_accounts[email]) return fail(409, @"account-exists", @"An account with this email already exists.");
		_accounts[email] = [@{@"authKey": body[@"authKey"] ?: @"", @"kdf": body[@"kdf"] ?: @{}, @"wrappedVaultKey": body[@"wrappedVaultKey"] ?: @""} mutableCopy];
		return reply(201, @{@"accountId": [[NSUUID UUID] UUIDString]});
	}
	if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/v1/sessions/params"]) {
		NSDictionary *account = _accounts[[self normalized:body[@"email"] ?: @""]];
		return reply(200, @{@"kdf": account[@"kdf"] ?: @{@"alg": @"pbkdf2-sha256", @"iterations": @600000}});
	}
	if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/v1/sessions"]) {
		NSString *email = [self normalized:body[@"email"] ?: @""];
		NSDictionary *account = _accounts[email];
		if (!account || ![account[@"authKey"] isEqualToString:body[@"authKey"] ?: @""]) return fail(401, @"bad-credentials", @"The email or password is wrong.");
		NSString *deviceID = [[NSUUID UUID] UUIDString];
		_devices[deviceID] = [@{@"name": body[@"deviceName"] ?: @"", @"email": email, @"gen": @(_generation), @"createdAt": @(1000 + _counter)} mutableCopy];
		NSString *access = [self newToken:@"at"], *refresh = [self newToken:@"rt"];
		_accessTokens[access] = deviceID; _refreshTokens[refresh] = deviceID;
		return reply(200, @{@"accessToken": access, @"refreshToken": refresh, @"deviceId": deviceID, @"accountId": @"acc", @"kdf": account[@"kdf"], @"wrappedVaultKey": account[@"wrappedVaultKey"], @"vaultGeneration": @(_generation)});
	}
	if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/v1/sessions/refresh"]) {
		NSString *token = body[@"refreshToken"] ?: @"";
		NSString *deviceID = _refreshTokens[token];
		if (!deviceID && _usedRefreshTokens[token]) { // reuse revokes the device
			NSString *victim = _usedRefreshTokens[token];
			[_devices removeObjectForKey:victim];
			for (NSString *k in [_refreshTokens allKeysForObject:victim]) [_refreshTokens removeObjectForKey:k];
			for (NSString *k in [_accessTokens allKeysForObject:victim]) [_accessTokens removeObjectForKey:k];
		}
		if (!deviceID || !_devices[deviceID]) return fail(401, @"bad-refresh", @"This device was signed out. Sign in again.");
		if ([_devices[deviceID][@"gen"] integerValue] != _generation) return fail(409, @"vault-reset", @"The vault was reset. Sign in again.");
		[_refreshTokens removeObjectForKey:token]; _usedRefreshTokens[token] = deviceID;
		NSString *access = [self newToken:@"at"], *refresh = [self newToken:@"rt"];
		_accessTokens[access] = deviceID; _refreshTokens[refresh] = deviceID;
		return reply(200, @{@"accessToken": access, @"refreshToken": refresh, @"vaultGeneration": @(_generation)});
	}
	if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/v1/password-resets"]) return reply(202, nil);
	if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/v1/password-resets/complete"]) {
		NSString *email = [self normalized:body[@"email"] ?: @""];
		if (!_accounts[email] || ![_invitations[email][@"code"] isEqualToString:body[@"code"] ?: @""]) return fail(400, @"invalid-code", @"That code isn't valid.");
		_accounts[email][@"authKey"] = body[@"authKey"] ?: @""; _accounts[email][@"kdf"] = body[@"kdf"] ?: @{}; _accounts[email][@"wrappedVaultKey"] = body[@"wrappedVaultKey"] ?: @"";
		[_items removeAllObjects]; _generation++; _accountVersion = 0;
		[_devices removeAllObjects]; [_accessTokens removeAllObjects]; [_refreshTokens removeAllObjects];
		return reply(204, nil);
	}
	if (![path hasPrefix:@"/v1/"]) return fail(404, @"not-found", @"No such endpoint.");

	// Authenticated routes
	NSString *deviceID = [self deviceForRequest:request];
	if (!deviceID) return fail(401, @"bad-token", @"The access token is missing, expired or revoked.");
	if ([_devices[deviceID][@"gen"] integerValue] != _generation) return fail(409, @"vault-reset", @"The vault was reset. Sign in again.");
	_devices[deviceID][@"lastSeenAt"] = @(2000 + _counter);

	if ([method isEqualToString:@"DELETE"] && [path isEqualToString:@"/v1/sessions/current"]) {
		[_devices removeObjectForKey:deviceID];
		return reply(204, nil);
	}
	if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/v1/devices"]) {
		NSMutableArray *list = [NSMutableArray array];
		for (NSString *did in [_devices.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
			NSDictionary *d = _devices[did];
			[list addObject:@{@"id": did, @"name": d[@"name"], @"createdAt": d[@"createdAt"], @"lastSeenAt": d[@"lastSeenAt"] ?: d[@"createdAt"], @"current": @([did isEqualToString:deviceID])}];
		}
		return reply(200, @{@"devices": list});
	}
	if ([method isEqualToString:@"DELETE"] && [path hasPrefix:@"/v1/devices/"]) {
		NSString *target = [path substringFromIndex:12];
		if (!_devices[target]) return fail(404, @"not-found", @"No such device.");
		[_devices removeObjectForKey:target];
		for (NSString *k in [_refreshTokens allKeysForObject:target]) [_refreshTokens removeObjectForKey:k];
		for (NSString *k in [_accessTokens allKeysForObject:target]) [_accessTokens removeObjectForKey:k];
		return reply(204, nil);
	}
	if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/v1/items"]) {
		long long since = 0; NSInteger limit = 500;
		for (NSURLQueryItem *q in [NSURLComponents componentsWithURL:request.URL resolvingAgainstBaseURL:NO].queryItems) {
			if ([q.name isEqualToString:@"since"]) since = q.value.longLongValue;
			if ([q.name isEqualToString:@"limit"]) limit = MIN(500, q.value.integerValue);
		}
		NSMutableArray *matches = [NSMutableArray array];
		for (NSString *iid in _items) if ([_items[iid][@"version"] longLongValue] > since) [matches addObject:iid];
		[matches sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) { return [_items[a][@"version"] compare:_items[b][@"version"]]; }];
		BOOL more = (NSInteger)matches.count > limit;
		NSMutableArray *page = [NSMutableArray array];
		for (NSString *iid in [matches subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)limit, matches.count))]) [page addObject:[self itemView:iid]];
		return reply(200, @{@"items": page, @"accountVersion": @(_accountVersion), @"more": @(more)});
	}
	if ([path hasPrefix:@"/v1/items/"] && ([method isEqualToString:@"PUT"] || [method isEqualToString:@"DELETE"])) {
		NSString *iid = [path substringFromIndex:10];
		NSString *ifMatch = [request valueForHTTPHeaderField:@"If-Match"];
		if (!ifMatch) return fail(400, @"invalid-request", @"If-Match is required.");
		long long expected = ifMatch.longLongValue;
		NSMutableDictionary *existing = _items[iid];
		long long current = existing ? [existing[@"version"] longLongValue] : 0;
		BOOL isPut = [method isEqualToString:@"PUT"];
		if (!isPut && (!existing || [existing[@"deleted"] boolValue])) return fail(404, @"not-found", @"No such item.");
		if (expected != current) return reply(409, @{@"error": @"conflict", @"message": @"The item changed elsewhere.", @"item": existing ? [self itemView:iid] : [NSNull null]});
		if (isPut) {
			NSString *kind = body[@"kind"], *ciphertext = body[@"ciphertext"];
			if (![kind isKindOfClass:[NSString class]] || ![ciphertext isKindOfClass:[NSString class]]) return fail(400, @"invalid-request", @"kind and ciphertext are required.");
			if ([self.refusedKinds containsObject:kind]) return fail(400, @"invalid-request", @"kind must be one of connection, keyfile, layout, queryscript, settings.");
			if (ciphertext.length > 262144) return fail(413, @"too-large", @"The item is too large.");
			_items[iid] = [@{@"kind": kind, @"ciphertext": ciphertext, @"deleted": @NO, @"version": @(++_accountVersion), @"updatedAt": @(3000 + _accountVersion)} mutableCopy];
		} else {
			existing[@"deleted"] = @YES; existing[@"ciphertext"] = [NSNull null]; existing[@"version"] = @(++_accountVersion);
		}
		return reply(200, @{@"version": _items[iid][@"version"]});
	}
	return fail(404, @"not-found", @"No such endpoint.");
}

@end
