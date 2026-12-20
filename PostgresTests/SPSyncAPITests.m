#import <XCTest/XCTest.h>
#import "../Source/Sync/SPSyncAPI.h"
#import "../Source/Sync/SPSyncCrypto.h"
#import "SPSyncFakeServer.h"

/// SPSyncAPI is synchronous and refuses the main thread, so every test body runs on a background queue.
@interface SPSyncAPITests : XCTestCase
@end

@implementation SPSyncAPITests
{
	SPSyncFakeServer *_server;
	SPSyncAPI *_api;
}

- (void)setUp
{
	_server = [[SPSyncFakeServer alloc] init];
	_api = [[SPSyncAPI alloc] initWithBaseURL:[NSURL URLWithString:@"http://127.0.0.1:8080"] transport:[_server transport]];
	[_server inviteEmail:@"a@b.c" code:@"CODE"];
}

- (void)onBackground:(void (^)(void))block
{
	XCTestExpectation *done = [self expectationWithDescription:@"background"];
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ block(); [done fulfill]; });
	[self waitForExpectationsWithTimeout:30 handler:nil];
}

- (void)createAndSignIn
{
	NSError *error = nil;
	NSDictionary *kdf = @{@"alg": @"pbkdf2-sha256", @"iterations": @600000};
	XCTAssertNotNil([_api createAccountWithEmail:@"a@b.c" invitationCode:@"CODE" authKey:@"AK" kdf:kdf wrappedVaultKey:@"v1.x.y" error:&error], @"%@", error);
	XCTAssertNotNil([_api signInWithEmail:@"a@b.c" authKey:@"AK" deviceName:@"Mac" error:&error], @"%@", error);
}

- (void)testSignInStoresTokens
{
	[self onBackground:^{
		__block NSString *notified = nil;
		self->_api.tokensChanged = ^(NSString *t) { notified = t; };
		[self createAndSignIn];
		XCTAssertTrue([self->_api.accessToken hasPrefix:@"at-"]);
		XCTAssertTrue([self->_api.refreshToken hasPrefix:@"rt-"]);
		XCTAssertEqualObjects(notified, self->_api.refreshToken);
		XCTAssertNotNil([self->_api devices:NULL][@"devices"]);
	}];
}

- (void)testErrorsCarryServerCodeAndMessage
{
	[self onBackground:^{
		NSError *error = nil;
		NSDictionary *r = [self->_api createAccountWithEmail:@"nobody@x.y" invitationCode:@"C" authKey:@"AK" kdf:@{} wrappedVaultKey:@"w" error:&error];
		XCTAssertNil(r);
		XCTAssertEqualObjects(error.domain, SPSyncErrorDomain);
		XCTAssertEqual(error.code, 403);
		XCTAssertEqualObjects(error.userInfo[SPSyncServerErrorKey], @"not-invited");
		XCTAssertEqualObjects(error.localizedDescription, @"This email hasn't been invited to the sync service.");
	}];
}

- (void)testExpiredAccessTokenRefreshesOnce
{
	[self onBackground:^{
		[self createAndSignIn];
		__block NSString *notified = nil;
		self->_api.tokensChanged = ^(NSString *t) { notified = t; };
		NSString *oldRefresh = self->_api.refreshToken;
		[self->_server expireAccessTokens];
		NSUInteger before = self->_server.requestLog.count;

		NSError *error = nil;
		XCTAssertNotNil([self->_api devices:&error], @"%@", error);
		NSArray *log = [self->_server.requestLog subarrayWithRange:NSMakeRange(before, self->_server.requestLog.count - before)];
		XCTAssertEqualObjects(log, (@[@"GET /v1/devices", @"POST /v1/sessions/refresh", @"GET /v1/devices"]));
		XCTAssertNotNil(notified);
		XCTAssertNotEqualObjects(notified, oldRefresh);
		XCTAssertEqualObjects(self->_api.refreshToken, notified);
	}];
}

- (void)testConcurrentBadTokenRefreshesOnce
{
	[self onBackground:^{
		[self createAndSignIn];
		[self->_server expireAccessTokens];

		// Gate: the first two bad-token answers are held until both calls have received one, so both calls
		// observe the expired token before either refreshes.
		SPSyncTransport inner = [self->_server transport];
		NSCondition *gate = [[NSCondition alloc] init];
		__block int arrived = 0;
		SPSyncTransport gated = ^(NSURLRequest *r, void (^c)(NSHTTPURLResponse *, NSData *, NSError *)) {
			inner(r, ^(NSHTTPURLResponse *resp, NSData *d, NSError *e) {
				if (resp.statusCode == 401) {
					[gate lock];
					if (++arrived <= 2) {
						NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:10];
						while (arrived < 2 && [gate waitUntilDate:limit]) {}
						[gate broadcast];
					}
					[gate unlock];
				}
				c(resp, d, e);
			});
		};
		SPSyncAPI *api = [[SPSyncAPI alloc] initWithBaseURL:[NSURL URLWithString:@"http://127.0.0.1:8080"] transport:gated];
		api.accessToken = self->_api.accessToken;
		api.refreshToken = self->_api.refreshToken;

		dispatch_group_t group = dispatch_group_create();
		__block NSDictionary *a = nil, *b = nil;
		__block NSError *ea = nil, *eb = nil;
		dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ a = [api devices:&ea]; });
		dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ b = [api devices:&eb]; });
		dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
		XCTAssertNotNil(a, @"%@", ea);
		XCTAssertNotNil(b, @"%@", eb);
		XCTAssertEqual(arrived, 2);
		NSUInteger refreshes = 0;
		for (NSString *l in self->_server.requestLog) if ([l isEqualToString:@"POST /v1/sessions/refresh"]) refreshes++;
		XCTAssertEqual(refreshes, 1u);
	}];
}

- (void)testDeviceRemovalAndTombstoneDelete
{
	[self onBackground:^{
		[self createAndSignIn];
		NSError *error = nil;
		[self->_api putItemWithID:@"t" kind:@"settings" ciphertext:@"v1.a.b" ifMatch:0 error:NULL];
		XCTAssertNotNil([self->_api deleteItemWithID:@"t" ifMatch:1 error:NULL]);
		XCTAssertNil([self->_api deleteItemWithID:@"t" ifMatch:2 error:&error]);
		XCTAssertEqual(error.code, 404);
		XCTAssertNil([self->_api deleteItemWithID:@"missing" ifMatch:0 error:&error]);
		XCTAssertEqualObjects(error.userInfo[SPSyncServerErrorKey], @"not-found");
		XCTAssertEqual(self->_server.accountVersion, 2);

		NSString *deviceID = [self->_api devices:NULL][@"devices"][0][@"id"];
		XCTAssertNotNil([self->_api removeDeviceWithID:deviceID error:&error], @"%@", error);
		XCTAssertNil([self->_api devices:&error]);
		XCTAssertEqualObjects(error.userInfo[SPSyncServerErrorKey], @"bad-refresh");
	}];
}

- (void)testBadRefreshFailsWithoutLoop
{
	[self onBackground:^{
		[self createAndSignIn];
		[self->_server revokeAllDevices];
		NSUInteger before = self->_server.requestLog.count;
		NSError *error = nil;
		XCTAssertNil([self->_api devices:&error]);
		XCTAssertEqualObjects(error.userInfo[SPSyncServerErrorKey], @"bad-refresh");
		XCTAssertEqual(error.code, 401);
		XCTAssertEqual(self->_server.requestLog.count - before, 2u);
	}];
}

- (void)testConflictReturnsItem
{
	[self onBackground:^{
		[self createAndSignIn];
		NSError *error = nil;
		NSDictionary *created = [self->_api putItemWithID:@"item-1" kind:@"connection" ciphertext:@"v1.a.b" ifMatch:0 error:&error];
		XCTAssertEqualObjects(created[@"version"], @1, @"%@", error);
		XCTAssertNil([self->_api putItemWithID:@"item-1" kind:@"connection" ciphertext:@"v1.c.d" ifMatch:0 error:&error]);
		XCTAssertEqual(error.code, 409);
		XCTAssertEqualObjects(error.userInfo[SPSyncServerErrorKey], @"conflict");
		NSDictionary *item = error.userInfo[SPSyncConflictItemKey];
		XCTAssertEqualObjects(item[@"id"], @"item-1");
		XCTAssertEqualObjects(item[@"ciphertext"], @"v1.a.b");
		XCTAssertEqualObjects(item[@"version"], @1);

		NSDictionary *page = [self->_api itemsSince:0 error:&error];
		XCTAssertEqual([page[@"items"] count], 1u);
		XCTAssertEqualObjects(page[@"accountVersion"], @1);
		XCTAssertEqualObjects(page[@"more"], @NO);
		XCTAssertNotNil([self->_api deleteItemWithID:@"item-1" ifMatch:1 error:&error], @"%@", error);
		XCTAssertEqualObjects([self->_api itemsSince:1 error:NULL][@"items"][0][@"deleted"], @YES);
		XCTAssertEqual(self->_server.itemsByID.count, 1u);
	}];
}

- (void)testRejectsPlainHTTPExceptLocalhost
{
	XCTAssertNil([[SPSyncAPI alloc] initWithBaseURL:[NSURL URLWithString:@"http://example.com"] transport:[_server transport]]);
	XCTAssertNotNil([[SPSyncAPI alloc] initWithBaseURL:[NSURL URLWithString:@"http://127.0.0.1:8080"] transport:[_server transport]]);
	XCTAssertNotNil([[SPSyncAPI alloc] initWithBaseURL:[NSURL URLWithString:@"http://localhost:8080"] transport:[_server transport]]);
	XCTAssertNotNil([[SPSyncAPI alloc] initWithBaseURL:[NSURL URLWithString:@"https://sync.hklobster.com"] transport:[_server transport]]);
}

- (void)testIfMatchHeaderSent
{
	[self onBackground:^{
		[self createAndSignIn];
		NSMutableArray<NSURLRequest *> *seen = [NSMutableArray array];
		SPSyncTransport inner = [self->_server transport];
		SPSyncAPI *api = [[SPSyncAPI alloc] initWithBaseURL:[NSURL URLWithString:@"http://127.0.0.1:8080"] transport:^(NSURLRequest *r, void (^c)(NSHTTPURLResponse *, NSData *, NSError *)) {
			[seen addObject:r]; inner(r, c);
		}];
		api.accessToken = self->_api.accessToken;
		[api putItemWithID:@"x" kind:@"settings" ciphertext:@"v1.a.b" ifMatch:0 error:NULL];
		[api putItemWithID:@"x" kind:@"settings" ciphertext:@"v1.c.d" ifMatch:1 error:NULL];
		XCTAssertEqualObjects([seen[0] valueForHTTPHeaderField:@"If-Match"], @"0");
		XCTAssertEqualObjects([seen[1] valueForHTTPHeaderField:@"If-Match"], @"1");
		XCTAssertTrue([[seen[0] valueForHTTPHeaderField:@"User-Agent"] hasPrefix:@"SequelPlus-Mac/"]);
		XCTAssertTrue([[seen[0] valueForHTTPHeaderField:@"Authorization"] hasPrefix:@"Bearer at-"]);
		XCTAssertEqualObjects(seen[0].URL.path, @"/v1/items/x");
	}];
}

@end
