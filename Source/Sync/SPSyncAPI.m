//
//  SPSyncAPI.m
//  Sequel Plus
//
//  Compiled with -fobjc-arc.
//

#import "SPSyncAPI.h"
#import "SPSyncCrypto.h"

NSString * const SPSyncServerErrorKey = @"SPSyncServerError";
NSString * const SPSyncConflictItemKey = @"SPSyncConflictItem";

@implementation SPSyncAPI
{
	NSURL *_baseURL;
	SPSyncTransport _transport;
	NSURLSession *_session;
	NSLock *_refreshLock; // serializes token refreshes: the server treats a reused refresh token as theft and revokes the device
}

- (instancetype)initWithBaseURL:(NSURL *)baseURL transport:(SPSyncTransport)transport
{
	NSString *scheme = baseURL.scheme.lowercaseString;
	NSString *host = baseURL.host.lowercaseString;
	BOOL local = [host isEqualToString:@"localhost"] || [host isEqualToString:@"127.0.0.1"];
	if (!host.length || !([scheme isEqualToString:@"https"] || ([scheme isEqualToString:@"http"] && local))) return nil;
	if ((self = [super init])) {
		_baseURL = baseURL;
		_refreshLock = [[NSLock alloc] init];
		if (transport) {
			_transport = [transport copy];
		} else {
			_session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]];
			NSURLSession *session = _session;
			_transport = [^(NSURLRequest *request, void (^completion)(NSHTTPURLResponse *, NSData *, NSError *)) {
				[[session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
					completion([response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil, data, error);
				}] resume];
			} copy];
		}
	}
	return self;
}

- (void)dealloc
{
	[_session invalidateAndCancel];
}

#pragma mark - Plumbing

static NSError *SPSyncMakeError(NSInteger code, NSString *serverError, NSString *message, NSDictionary *item)
{
	NSMutableDictionary *info = [NSMutableDictionary dictionary];
	info[NSLocalizedDescriptionKey] = message.length ? message : NSLocalizedString(@"The sync service couldn't be reached or answered unexpectedly.", @"sync: generic API error");
	if (serverError) info[SPSyncServerErrorKey] = serverError;
	if (item) info[SPSyncConflictItemKey] = item;
	return [NSError errorWithDomain:SPSyncErrorDomain code:code userInfo:info];
}

- (NSURLRequest *)requestWithMethod:(NSString *)method path:(NSString *)path body:(NSDictionary *)body ifMatch:(NSNumber *)ifMatch bearer:(NSString *)bearer
{
	NSString *base = _baseURL.absoluteString;
	while ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
	NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[base stringByAppendingString:path]]];
	request.HTTPMethod = method;
	request.timeoutInterval = 30;
	[request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
	NSString *version = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"0";
	[request setValue:[SPSyncUserAgentPrefix stringByAppendingString:version] forHTTPHeaderField:@"User-Agent"];
	if (body) {
		request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
		[request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
	}
	if (ifMatch) [request setValue:ifMatch.stringValue forHTTPHeaderField:@"If-Match"];
	if (bearer) [request setValue:[@"Bearer " stringByAppendingString:bearer] forHTTPHeaderField:@"Authorization"];
	return request;
}

/// One blocking round trip. Returns the decoded body (empty dictionary for 204/empty) or nil with *error set.
- (NSDictionary *)performRequest:(NSURLRequest *)request error:(NSError **)error
{
	dispatch_semaphore_t done = dispatch_semaphore_create(0);
	__block NSHTTPURLResponse *response = nil;
	__block NSData *data = nil;
	__block NSError *transportError = nil;
	_transport(request, ^(NSHTTPURLResponse *r, NSData *d, NSError *e) {
		response = r; data = d; transportError = e;
		dispatch_semaphore_signal(done);
	});
	dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);

	if (!response) {
		if (error) *error = SPSyncMakeError(0, nil, transportError.localizedDescription, nil);
		return nil;
	}
	id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
	NSDictionary *dict = [json isKindOfClass:[NSDictionary class]] ? json : nil;
	if (response.statusCode >= 200 && response.statusCode < 300) {
		if (dict) return dict;
		if (!data.length) return @{};
		if (error) *error = SPSyncMakeError(response.statusCode, nil, NSLocalizedString(@"The sync service sent an answer that isn't valid.", @"sync: bad JSON"), nil);
		return nil;
	}
	NSDictionary *item = [dict[@"item"] isKindOfClass:[NSDictionary class]] ? dict[@"item"] : nil;
	if (error) *error = SPSyncMakeError(response.statusCode, [dict[@"error"] isKindOfClass:[NSString class]] ? dict[@"error"] : nil,
	                                    [dict[@"message"] isKindOfClass:[NSString class]] ? dict[@"message"] : nil, item);
	return nil;
}

- (NSDictionary *)callMethod:(NSString *)method path:(NSString *)path body:(NSDictionary *)body ifMatch:(NSNumber *)ifMatch authorized:(BOOL)authorized error:(NSError **)error
{
	NSAssert(![NSThread isMainThread], @"SPSyncAPI is synchronous and must not be called on the main thread");
	NSString *tokenUsed = authorized ? self.accessToken : nil; // the value that goes into this request's Authorization header
	NSError *firstError = nil;
	NSDictionary *result = [self performRequest:[self requestWithMethod:method path:path body:body ifMatch:ifMatch bearer:tokenUsed] error:&firstError];
	if (result) return result;

	if (authorized && firstError.code == 401 && [firstError.userInfo[SPSyncServerErrorKey] isEqualToString:@"bad-token"]) {
		NSString *newRefreshToken = nil;
		[_refreshLock lock];
		NSString *currentAccess = self.accessToken;
		NSString *refreshToken = self.refreshToken; // read once; a concurrent sign-out may clear it
		// Another call may have refreshed while this one waited: then just retry with the new access token
		BOOL refreshedMeanwhile = currentAccess && ![currentAccess isEqualToString:tokenUsed ?: @""];
		if (!refreshedMeanwhile) {
			if (!refreshToken) {
				[_refreshLock unlock];
				if (error) *error = firstError;
				return nil;
			}
			NSError *refreshError = nil;
			NSDictionary *tokens = [self performRequest:[self requestWithMethod:@"POST" path:@"/v1/sessions/refresh" body:@{@"refreshToken": refreshToken} ifMatch:nil bearer:nil] error:&refreshError];
			if (!tokens) {
				[_refreshLock unlock];
				if (error) *error = refreshError;
				return nil;
			}
			newRefreshToken = [self storeTokens:tokens];
			currentAccess = self.accessToken;
		}
		[_refreshLock unlock];
		if (newRefreshToken && self.tokensChanged) self.tokensChanged(newRefreshToken); // outside the lock: the callback may call the API
		return [self performRequest:[self requestWithMethod:method path:path body:body ifMatch:ifMatch bearer:currentAccess] error:error];
	}
	if (error) *error = firstError;
	return nil;
}

/// Stores the tokens of an answer; returns the new refresh token (nil if the answer had none). Doesn't notify.
- (NSString *)storeTokens:(NSDictionary *)tokens
{
	if ([tokens[@"accessToken"] isKindOfClass:[NSString class]]) self.accessToken = tokens[@"accessToken"];
	NSString *refresh = [tokens[@"refreshToken"] isKindOfClass:[NSString class]] ? tokens[@"refreshToken"] : nil;
	if (refresh) self.refreshToken = refresh;
	return refresh;
}

static NSString *SPSyncPathComponent(NSString *s)
{
	return [s stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLPathAllowedCharacterSet]] ?: s;
}

#pragma mark - Routes

- (NSDictionary *)kdfForEmail:(NSString *)email error:(NSError **)error
{
	return [self callMethod:@"POST" path:@"/v1/sessions/params" body:@{@"email": email} ifMatch:nil authorized:NO error:error];
}

- (NSDictionary *)createAccountWithEmail:(NSString *)email invitationCode:(NSString *)code authKey:(NSString *)authKey kdf:(NSDictionary *)kdf wrappedVaultKey:(NSString *)wrappedVaultKey error:(NSError **)error
{
	return [self callMethod:@"POST" path:@"/v1/accounts" body:@{@"email": email, @"invitationCode": code, @"authKey": authKey, @"kdf": kdf, @"wrappedVaultKey": wrappedVaultKey} ifMatch:nil authorized:NO error:error];
}

- (NSDictionary *)signInWithEmail:(NSString *)email authKey:(NSString *)authKey deviceName:(NSString *)deviceName error:(NSError **)error
{
	NSDictionary *result = [self callMethod:@"POST" path:@"/v1/sessions" body:@{@"email": email, @"authKey": authKey, @"deviceName": deviceName} ifMatch:nil authorized:NO error:error];
	NSString *refresh = result ? [self storeTokens:result] : nil;
	if (refresh && self.tokensChanged) self.tokensChanged(refresh);
	return result;
}

- (NSDictionary *)signOutDevice:(NSError **)error
{
	return [self callMethod:@"DELETE" path:@"/v1/sessions/current" body:nil ifMatch:nil authorized:YES error:error];
}

- (NSDictionary *)devices:(NSError **)error
{
	return [self callMethod:@"GET" path:@"/v1/devices" body:nil ifMatch:nil authorized:YES error:error];
}

- (NSDictionary *)removeDeviceWithID:(NSString *)deviceID error:(NSError **)error
{
	return [self callMethod:@"DELETE" path:[@"/v1/devices/" stringByAppendingString:SPSyncPathComponent(deviceID)] body:nil ifMatch:nil authorized:YES error:error];
}

- (NSDictionary *)itemsSince:(long long)since error:(NSError **)error
{
	return [self callMethod:@"GET" path:[NSString stringWithFormat:@"/v1/items?since=%lld&limit=500", since] body:nil ifMatch:nil authorized:YES error:error];
}

- (NSDictionary *)putItemWithID:(NSString *)itemID kind:(NSString *)kind ciphertext:(NSString *)ciphertext ifMatch:(long long)ifMatch error:(NSError **)error
{
	return [self callMethod:@"PUT" path:[@"/v1/items/" stringByAppendingString:SPSyncPathComponent(itemID)] body:@{@"kind": kind, @"ciphertext": ciphertext} ifMatch:@(ifMatch) authorized:YES error:error];
}

- (NSDictionary *)deleteItemWithID:(NSString *)itemID ifMatch:(long long)ifMatch error:(NSError **)error
{
	return [self callMethod:@"DELETE" path:[@"/v1/items/" stringByAppendingString:SPSyncPathComponent(itemID)] body:nil ifMatch:@(ifMatch) authorized:YES error:error];
}

- (NSDictionary *)requestPasswordResetForEmail:(NSString *)email error:(NSError **)error
{
	return [self callMethod:@"POST" path:@"/v1/password-resets" body:@{@"email": email} ifMatch:nil authorized:NO error:error];
}

- (NSDictionary *)completePasswordResetWithEmail:(NSString *)email code:(NSString *)code authKey:(NSString *)authKey kdf:(NSDictionary *)kdf wrappedVaultKey:(NSString *)wrappedVaultKey error:(NSError **)error
{
	return [self callMethod:@"POST" path:@"/v1/password-resets/complete" body:@{@"email": email, @"code": code, @"authKey": authKey, @"kdf": kdf, @"wrappedVaultKey": wrappedVaultKey} ifMatch:nil authorized:NO error:error];
}

@end
