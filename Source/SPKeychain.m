//
//  SPKeychain.m
//  sequel-pro
//
//  Created by Lorenz Textor (lorenz@textor.ch) on December 25, 2002.
//  Copyright (c) 2002-2003 Lorenz Textor. All rights reserved.
//  Copyright (c) 2012 Sequel Pro Team. All rights reserved.
//
//  Permission is hereby granted, free of charge, to any person
//  obtaining a copy of this software and associated documentation
//  files (the "Software"), to deal in the Software without
//  restriction, including without limitation the rights to use,
//  copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the
//  Software is furnished to do so, subject to the following
//  conditions:
//
//  The above copyright notice and this permission notice shall be
//  included in all copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
//  EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES
//  OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
//  NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
//  HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
//  WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
//  FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR
//  OTHER DEALINGS IN THE SOFTWARE.
//
//  More info at <https://github.com/sequelpro/sequelpro>

#import "SPKeychain.h"
#if !TARGET_OS_IPHONE
#import "SPAlertSheets.h"
#import "SPOSInfo.h"
#endif

#import <Security/Security.h>
#import <CoreFoundation/CoreFoundation.h>

// Set while "Favorites and passwords" sync mode is on (see +setRouter:), and by tests (+setBackend:). Guarded by
// @synchronized([SPKeychain class]); retained (manual retain/release).
static id<SPKeychainRouter> SPKeychainRouterInstance = nil;
static id<SPKeychainBackend> SPKeychainBackendInstance = nil;
static void (^SPKeychainErrorReporter)(NSString *, NSString *) = nil;

/// Tells the person a Keychain call failed (an alert on the main window), or the tests' reporter. alert NO: only the
/// reporter (the backend is a test stand-in; its failures never show an alert).
static void SPKeychainReportErrorWithAlert(NSString *title, NSString *message, BOOL alert)
{
	void (^reporter)(NSString *, NSString *) = nil;
	@synchronized ([SPKeychain class]) { reporter = [[SPKeychainErrorReporter retain] autorelease]; }
	if (reporter) {
		reporter(title, message);
		return;
	}
#if TARGET_OS_IPHONE
	// Sequel Plus for iPad: the error reporter is the only UI path (the app sets one)
	(void)alert;
	NSLog(@"%@: %@", title, message);
#else
	if (alert) SPOnewayAlertSheet(title, [NSApp mainWindow], message);
#endif
}

#if !TARGET_OS_IPHONE
static void SPKeychainReportError(NSString *title, NSString *message)
{
	SPKeychainReportErrorWithAlert(title, message, YES);
}
#endif

#if TARGET_OS_IPHONE
/**
 * Sequel Plus for iPad: the Keychain SPKeychain uses when no test backend is set — the iOS Keychain through SecItem.
 * Generic-password items: service = name, account = account, the label kept, readable after the first unlock (sync
 * and tunnels may run while the device is locked). No call shows any UI. The legacy SecKeychain* API is macOS-only.
 */
@interface SPKeychainSecItemBackend : NSObject <SPKeychainBackend>
@end

@implementation SPKeychainSecItemBackend

static NSMutableDictionary *SPKeychainItemQuery(NSString *name, NSString *account)
{
	return [NSMutableDictionary dictionaryWithDictionary:@{
		(id)kSecClass: (id)kSecClassGenericPassword,
		(id)kSecAttrService: name ? name : @"",
		(id)kSecAttrAccount: account ? account : @"",
	}];
}

static void SPKeychainQueryWithoutUI(NSMutableDictionary *query)
{
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
	[query setObject:(id)kSecUseAuthenticationUIFail forKey:(id)kSecUseAuthenticationUI];
#pragma clang diagnostic pop
}

- (OSStatus)keychainCopyPassword:(NSString **)password forName:(NSString *)name account:(NSString *)account allowUI:(BOOL)allowUI
{
	NSMutableDictionary *query = SPKeychainItemQuery(name, account);
	[query setObject:(id)kCFBooleanTrue forKey:(id)kSecReturnData];
	[query setObject:(id)kSecMatchLimitOne forKey:(id)kSecMatchLimit];
	if (!allowUI) SPKeychainQueryWithoutUI(query);

	CFTypeRef result = NULL;
	OSStatus status = SecItemCopyMatching((CFDictionaryRef)query, &result);
	if (status == errSecSuccess) {
		NSString *value = nil;
		if (result && CFGetTypeID(result) == CFDataGetTypeID()) {
			value = [[[NSString alloc] initWithData:(NSData *)result encoding:NSUTF8StringEncoding] autorelease];
		}
		if (!value) status = errSecDecode;
		else if (password) *password = value;
	}
	if (result) CFRelease(result);
	return status;
}

- (BOOL)keychainItemExistsForName:(NSString *)name account:(NSString *)account
{
	NSMutableDictionary *query = SPKeychainItemQuery(name, account);
	[query setObject:(id)kCFBooleanTrue forKey:(id)kSecReturnAttributes];
	[query setObject:(id)kSecMatchLimitOne forKey:(id)kSecMatchLimit];
	SPKeychainQueryWithoutUI(query);

	CFTypeRef result = NULL;
	BOOL found = SecItemCopyMatching((CFDictionaryRef)query, &result) == errSecSuccess;
	if (result) CFRelease(result);
	return found;
}

- (OSStatus)keychainAddPassword:(NSString *)password forName:(NSString *)name account:(NSString *)account label:(NSString *)label
{
	NSData *data = [password dataUsingEncoding:NSUTF8StringEncoding];
	if (!data) return errSecParam;
	NSMutableDictionary *item = SPKeychainItemQuery(name, account);
	[item setObject:(label ? label : @"") forKey:(id)kSecAttrLabel];
	[item setObject:data forKey:(id)kSecValueData];
	[item setObject:(id)kSecAttrAccessibleAfterFirstUnlock forKey:(id)kSecAttrAccessible];
	return SecItemAdd((CFDictionaryRef)item, NULL);
}

- (OSStatus)keychainDeleteForName:(NSString *)name account:(NSString *)account
{
	return SecItemDelete((CFDictionaryRef)SPKeychainItemQuery(name, account));
}

- (OSStatus)keychainUpdateName:(NSString *)name account:(NSString *)account toName:(NSString *)newName account:(NSString *)newAccount password:(NSString *)password
{
	NSData *data = [(password ? password : @"") dataUsingEncoding:NSUTF8StringEncoding];
	if (!data) return errSecParam;
	NSDictionary *changes = @{
		(id)kSecAttrService: newName ? newName : @"",
		(id)kSecAttrAccount: newAccount ? newAccount : @"",
		(id)kSecValueData: data,
	};
	return SecItemUpdate((CFDictionaryRef)SPKeychainItemQuery(name, account), (CFDictionaryRef)changes);
}

@end

static id<SPKeychainBackend> SPKeychainSystemBackend(void)
{
	static SPKeychainSecItemBackend *backend = nil;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ backend = [[SPKeychainSecItemBackend alloc] init]; });
	return backend;
}
#endif

@interface SPKeychain ()
+ (id<SPKeychainBackend>)backend;
- (id<SPKeychainRouter>)routerForName:(NSString *)name;
@end

@implementation SPKeychain

@synthesize bypassesRouter;

#pragma mark - Routing

+ (void)setRouter:(id<SPKeychainRouter>)router
{
	@synchronized ([SPKeychain class]) {
		if (router == SPKeychainRouterInstance) return;
		[SPKeychainRouterInstance release];
		SPKeychainRouterInstance = [router retain];
	}
}

+ (id<SPKeychainRouter>)router
{
	id<SPKeychainRouter> router;
	@synchronized ([SPKeychain class]) {
		router = [[SPKeychainRouterInstance retain] autorelease];
	}
	return router;
}

+ (BOOL)routesName:(NSString *)name
{
	if (![name isKindOfClass:[NSString class]]) return NO;
	if ([name isEqualToString:@"SSH"]) return YES; // SSH key passphrases (service "SSH", account = key path)
	if ([name isEqualToString:@"Sequel Plus Sync"]) return NO; // the sync account's own item
	return [name hasPrefix:@"Sequel Plus "]; // "Sequel Plus : ", "Sequel Plus SSHTunnel : ", "Sequel Plus (PostgreSQL) …"
}

+ (void)setBackend:(id<SPKeychainBackend>)backend
{
	@synchronized ([SPKeychain class]) {
		if (backend == SPKeychainBackendInstance) return;
		[SPKeychainBackendInstance release];
		SPKeychainBackendInstance = [backend retain];
	}
}

+ (void)setErrorReporter:(void (^)(NSString *, NSString *))reporter
{
	@synchronized ([SPKeychain class]) {
		void (^copy)(NSString *, NSString *) = [reporter copy];
		[SPKeychainErrorReporter release];
		SPKeychainErrorReporter = copy;
	}
}

+ (id<SPKeychainBackend>)backend
{
	id<SPKeychainBackend> backend;
	@synchronized ([SPKeychain class]) {
		backend = [[SPKeychainBackendInstance retain] autorelease];
	}
#if TARGET_OS_IPHONE
	if (!backend) backend = SPKeychainSystemBackend(); // the iOS Keychain (SecItem) unless a test set one
#endif
	return backend;
}

/**
 * The router that answers for this name, or nil when the name goes to the Keychain.
 */
- (id<SPKeychainRouter>)routerForName:(NSString *)name
{
	if (bypassesRouter || ![SPKeychain routesName:name]) return nil;
	return [SPKeychain router];
}

/**
 * Runs block with Keychain user interaction off. The switch is process-wide, so brackets are serialised (a recursive
 * lock: nesting on one thread is fine) and the previous setting is restored afterwards.
 */
- (void)performWithoutUserInteraction:(void (^)(void))block
{
	if (!block) return;

	static NSRecursiveLock *bracketLock;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ bracketLock = [[NSRecursiveLock alloc] init]; });

	[bracketLock lock];
#if TARGET_OS_IPHONE
	// iOS has no process-wide Keychain interaction switch; the backend's reads ask for no UI themselves
	@try {
		block();
	}
	@finally {
		[bracketLock unlock];
	}
#else
	Boolean previous = true;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
	if (SecKeychainGetUserInteractionAllowed(&previous) != errSecSuccess) previous = true;
	SecKeychainSetUserInteractionAllowed(false);
	@try {
		block();
	}
	@finally {
		SecKeychainSetUserInteractionAllowed(previous);
#pragma clang diagnostic pop
		[bracketLock unlock];
	}
#endif
}

/**
 * Reads a password with Keychain UI suppressed; see the header.
 */
- (NSString *)passwordSilentlyForName:(NSString *)name account:(NSString *)account status:(OSStatus *)status
{
#if TARGET_OS_IPHONE
	// No SecKeychainRef on iOS: the backend (the iOS Keychain, or a test's) reads it without UI
	if (!name) name = @"";
	if (!account) account = @"";
	NSString *password = nil;
	OSStatus found = [[SPKeychain backend] keychainCopyPassword:&password forName:name account:account allowUI:NO];
	if (status) *status = found;
	return (found == errSecSuccess) ? password : nil;
#else
	return [self passwordSilentlyForName:name account:account keychain:NULL status:status];
#endif
}

#if !TARGET_OS_IPHONE
- (NSString *)passwordSilentlyForName:(NSString *)name account:(NSString *)account keychain:(SecKeychainRef)keychain status:(OSStatus *)status
{
	if (!name) name = @"";
	if (!account) account = @"";

	__block NSString *password = nil;
	__block OSStatus found = errSecItemNotFound;

	id<SPKeychainBackend> backend = keychain ? nil : [SPKeychain backend];

	[self performWithoutUserInteraction:^{
		if (backend) {
			NSString *copied = nil;
			found = [backend keychainCopyPassword:&copied forName:name account:account allowUI:NO];
			if (found == errSecSuccess) password = [[copied retain] autorelease];
			return;
		}

		NSMutableDictionary *query = [NSMutableDictionary dictionaryWithDictionary:@{
			(id)kSecClass: (id)kSecClassGenericPassword,
			(id)kSecAttrService: name,
			(id)kSecAttrAccount: account,
			(id)kSecReturnData: (id)kCFBooleanTrue,
			(id)kSecMatchLimit: (id)kSecMatchLimitOne,
		}];
		// Data-protection items honour this; legacy (file keychain) items only the interaction switch above
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
		[query setObject:(id)kSecUseAuthenticationUIFail forKey:(id)kSecUseAuthenticationUI];
#pragma clang diagnostic pop
		if (keychain) [query setObject:@[(id)keychain] forKey:(id)kSecMatchSearchList];

		CFTypeRef result = NULL;
		found = SecItemCopyMatching((CFDictionaryRef)query, &result);
		if (found == errSecSuccess && result && CFGetTypeID(result) == CFDataGetTypeID()) {
			password = [[[NSString alloc] initWithData:(NSData *)result encoding:NSUTF8StringEncoding] autorelease];
		}
		if (result) CFRelease(result);
	}];

	if (status) *status = found;
	return password;
}
#endif

#pragma mark - Keychain access

- (id)init
{
	if (!(self = [super init])) {
		return nil;
	}
	
	NSString *cleartext = [NSProcessInfo processInfo].environment[@"LIBMYSQL_ENABLE_CLEARTEXT_PLUGIN"];
	if (cleartext != nil) {
		NSLog(@"LIBMYSQL_ENABLE_CLEARTEXT_PLUGIN is set. Disabling keychain access. See Issue #2437");
		
		[self release];
		return nil;
	}
	
	return self;
}

/**
 * Add the supplied password to the user's Keychain using the supplied name and account.
 */
- (void)addPassword:(NSString *)password forName:(NSString *)name account:(NSString *)account
{
	[self addPassword:password forName:name account:account withLabel:name];
}

/**
 * Add the supplied password to the user's Keychain using the supplied name, account, and label.
 */
- (void)addPassword:(NSString *)password forName:(NSString *)name account:(NSString *)account withLabel:(NSString *)label;
{
	// If a nil password was supplied, do nothing.
	if (!password) return;

	// Check supplied variables and replaces nils with empty strings
	if (!name) name = @"";
	if (!account) account = @"";
	if (!label) label = @"";

	// "Favorites and passwords" sync mode: the sync store holds it (and replaces an older one)
	id<SPKeychainRouter> router = [self routerForName:name];
	if (router) {
		[router routerSetPassword:password forName:name account:account];
		return;
	}

#if TARGET_OS_IPHONE
	// Sequel Plus for iPad: +backend is never nil here, so failures go to the error reporter (the only UI path)
	OSStatus status = [self addPasswordSilently:password forName:name account:account withLabel:label];
	if (status != noErr && status != errSecDuplicateItem) {
		SPKeychainReportErrorWithAlert(NSLocalizedString(@"Error adding password to Keychain", @"error adding password to keychain message"),
			[NSString stringWithFormat:NSLocalizedString(@"An error occured while trying to add the password to your Keychain. Repairing your Keychain might resolve this, but if it doesn't please report it to the Sequel Pro team, supplying the error code %i.", @"error adding password to keychain informative message"), (int)status], NO);
	}
#else
	BOOL tested = [SPKeychain backend] != nil;
	OSStatus status = [self addPasswordSilently:password forName:name account:account withLabel:label];
	if (status != noErr && status != errSecDuplicateItem && !tested) {
		SPOnewayAlertSheet(
			NSLocalizedString(@"Error adding password to Keychain", @"error adding password to keychain message"),
			[NSApp mainWindow],
			[NSString stringWithFormat:NSLocalizedString(@"An error occured while trying to add the password to your Keychain. Repairing your Keychain might resolve this, but if it doesn't please report it to the Sequel Pro team, supplying the error code %i.", @"error adding password to keychain informative message"), status]
		);
	}
#endif
}

- (OSStatus)addPasswordSilently:(NSString *)password forName:(NSString *)name account:(NSString *)account withLabel:(NSString *)label
{
#if !TARGET_OS_IPHONE
	OSStatus status;
	SecTrustedApplicationRef sequelProRef, sequelProHelperRef;
	SecAccessRef passwordAccessRef = NULL;
	SecKeychainAttribute attributes[4];
	SecKeychainAttributeList attList;
#endif

	if (!password) return errSecParam;
	if (!name) name = @"";
	if (!account) account = @"";
	if (!label) label = @"";

	id<SPKeychainBackend> backend = [SPKeychain backend];
	if (backend) {
		if ([backend keychainItemExistsForName:name account:account]) return errSecDuplicateItem;
		return [backend keychainAddPassword:password forName:name account:account label:label];
	}

#if TARGET_OS_IPHONE
	return errSecUnimplemented; // not reached: +backend is never nil on iOS
#else
	// Check if password already exists before adding
	if ([self passwordExistsForName:name account:account]) return errSecDuplicateItem;

	// Create a trusted access list with two items - ourselves and the SSH pass app
	NSString *helperPath = [[[NSBundle mainBundle] resourcePath] stringByAppendingPathComponent:@"SequelProTunnelAssistant"];

	if ((SecTrustedApplicationCreateFromPath(NULL, &sequelProRef) == noErr) &&
		(SecTrustedApplicationCreateFromPath([helperPath UTF8String], &sequelProHelperRef) == noErr)) {

		NSArray *trustedApps = [NSArray arrayWithObjects:(id)sequelProRef, (id)sequelProHelperRef, nil];

		status = SecAccessCreate((CFStringRef)name, (CFArrayRef)trustedApps, &passwordAccessRef);

		if (status != noErr) {
			NSLog(@"Error (%i) while trying to create access list for name: %@ account: %@", (int)status, name, account);
			passwordAccessRef = NULL;
		}
	}

	// Set up the item attributes
	attributes[0].tag = kSecGenericItemAttr;
	attributes[0].data = "application password";
	attributes[0].length = 20;
	attributes[1].tag = kSecLabelItemAttr;
	attributes[1].data = (unichar *)[label UTF8String];
	attributes[1].length = (UInt32)strlen([label UTF8String]);
	attributes[2].tag = kSecAccountItemAttr;
	attributes[2].data = (unichar *)[account UTF8String];
	attributes[2].length = (UInt32)strlen([account UTF8String]);
	attributes[3].tag = kSecServiceItemAttr;
	attributes[3].data = (unichar *)[name UTF8String];
	attributes[3].length = (UInt32)strlen([name UTF8String]);
	attList.count = 4;
	attList.attr = attributes;

	// Create the keychain item
	status = SecKeychainItemCreateFromContent(
		kSecGenericPasswordItemClass,			// Generic password type
		&attList,								// The attribute list created for the keychain item
		(UInt32)strlen([password UTF8String]),	// Length of password
		[password UTF8String],					// Password data
		NULL,									// Default keychain
		passwordAccessRef,						// Access list for this keychain
		NULL);									// The item reference

	if (passwordAccessRef) CFRelease(passwordAccessRef);

	if (status != noErr) NSLog(@"Error (%i) while trying to add password for name: %@ account: %@", (int)status, name, account);
	return status;
#endif
}

/**
 * Get a password from the user's Keychain for the supplied name and account.
 */
- (NSString *)getPasswordForName:(NSString *)name account:(NSString *)account
{
	OSStatus status;
	
#if !TARGET_OS_IPHONE
	void *passwordData;
	UInt32 passwordLength;
	SecKeychainItemRef itemRef;
#endif
	NSString *password = nil;

	// Check supplied variables and replaces nils with empty strings
	if (!name) name = @"";
	if (!account) account = @"";

	id<SPKeychainRouter> router = [self routerForName:name];
	if (router) return [router routerPasswordForName:name account:account];

	id<SPKeychainBackend> backend = [SPKeychain backend];
	if (backend) {
		status = [backend keychainCopyPassword:&password forName:name account:account allowUI:YES];
		return (status == errSecSuccess) ? password : nil;
	}

#if TARGET_OS_IPHONE
	return nil; // not reached: +backend is never nil on iOS
#else
	status = SecKeychainFindGenericPassword(
											NULL,									// default keychain
											(UInt32)strlen([name UTF8String]),		// length of service name (bytes)
											[name UTF8String],						// service name

											(UInt32)strlen([account UTF8String]),	// length of account name (bytes)
											[account UTF8String],					// account name
											&passwordLength,						// length of password
											&passwordData,							// pointer to password data
											&itemRef								// the item reference
											);
	
	if (status == noErr) {

		// Create a \0 terminated cString out of passwordData
		char passwordBuf[passwordLength + 1];
		strncpy(passwordBuf, passwordData, (size_t)passwordLength);
		passwordBuf[passwordLength] = '\0';

		password = [NSString stringWithCString:passwordBuf encoding:NSUTF8StringEncoding];

		// Free the data allocated by SecKeychainFindGenericPassword:
		SecKeychainItemFreeContent(
									NULL,           // No attribute data to release
									passwordData    // Release data
									);
	}

	return password;
#endif
}

/**
 * Delete a password from the user's Keychain for the supplied name and account.
 */
- (void)deletePasswordForName:(NSString *)name account:(NSString *)account
{
#if !TARGET_OS_IPHONE
	OSStatus status;
	SecKeychainItemRef itemRef = nil;
#endif

	// Check supplied variables and replaces nils with empty strings
	if (!name) name = @"";
	if (!account) account = @"";

	id<SPKeychainRouter> router = [self routerForName:name];
	if (router) {
		[router routerDeletePasswordForName:name account:account];
		return;
	}

	id<SPKeychainBackend> backend = [SPKeychain backend];
	if (backend) {
		if ([backend keychainItemExistsForName:name account:account]) [backend keychainDeleteForName:name account:account];
		return;
	}

#if !TARGET_OS_IPHONE
	// Check if password already exists before deleting
	if ([self passwordExistsForName:name account:account]) {
		status = SecKeychainFindGenericPassword(
												NULL,									// default keychain
												(UInt32)strlen([name UTF8String]),		// length of service name
												[name UTF8String],						// service name
												(UInt32)strlen([account UTF8String]),	// length of account name
												[account UTF8String],					// account name
												nil,									// length of password
												nil,									// pointer to password data
												&itemRef								// the item reference
												);
		
		if (status == noErr) {
			status = SecKeychainItemDelete(itemRef);
			
			if (status != noErr) {
				NSLog(@"Error (%i) while trying to delete password for name: %@ account: %@", (int)status, name, account);
			}
		}
		
		if (itemRef) CFRelease(itemRef);
	}
#endif
}

/**
 * Checks the user's Keychain to see if a password for the supplied name and account exists.
 */
- (BOOL)passwordExistsForName:(NSString *)name account:(NSString *)account
{
	if (!name) name = @"";
	if (!account) account = @"";

	id<SPKeychainRouter> router = [self routerForName:name];
	if (router) return [router routerHasPasswordForName:name account:account];

	id<SPKeychainBackend> backend = [SPKeychain backend];
	if (backend) return [backend keychainItemExistsForName:name account:account];

#if TARGET_OS_IPHONE
	return NO; // not reached: +backend is never nil on iOS
#else
	// "kSecClassGenericPassword" was introduced with the 10.7 SDK.
	// It won't work on 10.6 either (meaning this code never matches properly there).
	if([SPOSInfo isOSVersionAtLeastMajor:10 minor:7 patch:0]) {
		NSMutableDictionary *query = [NSMutableDictionary dictionary];
		
		[query setObject:(id)kSecClassGenericPassword forKey:(id)kSecClass];
		[query setObject:(id)kCFBooleanTrue forKey:(id)kSecReturnAttributes];
		[query setObject:(id)kSecMatchLimitOne forKey:(id)kSecMatchLimit];
		
		[query setObject:account forKey:(id)kSecAttrAccount];
		[query setObject:name forKey:(id)kSecAttrService];
		
		CFDictionaryRef result = NULL;
		
		BOOL found = SecItemCopyMatching((CFDictionaryRef)query, (CFTypeRef *)&result) == errSecSuccess;
		if (result) CFRelease(result);
		return found;
	}

	//Version for 10.6

	SecKeychainItemRef item;
	SecKeychainSearchRef search = NULL;
	NSInteger numberOfItemsFound = 0;
	SecKeychainAttributeList list;
	SecKeychainAttribute attributes[2];
	
	// Check supplied variables and replaces nils with empty strings
	if (!name) name = @"";
	if (!account) account = @"";
	
	attributes[0].tag    = kSecAccountItemAttr;
	attributes[0].data   = (void *)[account UTF8String];			// Account name
	attributes[0].length = (UInt32)strlen([account UTF8String]);	// Length of account name (bytes)
	
	attributes[1].tag    = kSecServiceItemAttr;
	attributes[1].data   = (void *)[name UTF8String];			// Service name
	attributes[1].length = (UInt32)strlen([name UTF8String]);	// Length of service name (bytes)

	list.count = 2;
	list.attr  = attributes;

	if (SecKeychainSearchCreateFromAttributes(NULL, kSecGenericPasswordItemClass, &list, &search) == noErr) {
		while (SecKeychainSearchCopyNext(search, &item) == noErr)
		{
			CFRelease(item);
			numberOfItemsFound++;
		}
	}

	if (search) CFRelease(search);

	return (numberOfItemsFound > 0);
#endif
}

/**
 * Change the password for a keychain item.  This should be used instead of
 * deleting and recreating the keychain item, as it allows preservation of
 * access lists and works around Lion cacheing issues.
 */
- (void)updateItemWithName:(NSString *)name account:(NSString *)account toPassword:(NSString *)password
{
	[self updateItemWithName:name account:account toName:name account:account password:password];
}

- (OSStatus)moveItemSilentlyWithName:(NSString *)name account:(NSString *)account toName:(NSString *)newName account:(NSString *)newAccount password:(NSString *)password
{
	if (![name length] || ![newName length] || !password) return errSecParam;
	if (!account) account = @"";
	if (!newAccount) newAccount = @"";

	id<SPKeychainBackend> backend = [SPKeychain backend];
	if (backend) return [backend keychainUpdateName:name account:account toName:newName account:newAccount password:password];

#if TARGET_OS_IPHONE
	return errSecUnimplemented; // not reached: +backend is never nil on iOS
#else
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
	SecKeychainItemRef itemRef = NULL;
	OSStatus status = SecKeychainFindGenericPassword(NULL, (UInt32)strlen([name UTF8String]), [name UTF8String],
	                                                 (UInt32)strlen([account UTF8String]), [account UTF8String], NULL, NULL, &itemRef);
	if (status != errSecSuccess || !itemRef) return status != errSecSuccess ? status : errSecItemNotFound;

	SecKeychainAttribute attributes[2];
	attributes[0].tag = kSecAccountItemAttr;
	attributes[0].data = (void *)[newAccount UTF8String];
	attributes[0].length = (UInt32)strlen([newAccount UTF8String]);
	attributes[1].tag = kSecServiceItemAttr;
	attributes[1].data = (void *)[newName UTF8String];
	attributes[1].length = (UInt32)strlen([newName UTF8String]);
	SecKeychainAttributeList attList = {2, attributes};
	status = SecKeychainItemModifyAttributesAndData(itemRef, &attList, (UInt32)strlen([password UTF8String]), [password UTF8String]);
	CFRelease(itemRef);
#pragma clang diagnostic pop

	return status;
#endif
}

/**
 * Change the details for a keychain item.  This should be used instead of
 * deleting and recreating the keychain item, as it allows preservation of
 * access lists and works around Lion cacheing issues.
 */
- (void)updateItemWithName:(NSString *)name account:(NSString *)account toName:(NSString *)newName account:(NSString *)newAccount password:(NSString *)password
{
	OSStatus status;
#if !TARGET_OS_IPHONE
	SecKeychainItemRef itemRef;
	SecKeychainAttribute attributes[2];
	SecKeychainAttributeList attList;
#endif

	if (!name) name = @"";
	if (!account) account = @"";
	if (!newName) newName = @"";
	if (!newAccount) newAccount = @"";

	// "Favorites and passwords" sync mode: the password follows the rename in the sync store (a favorite's Keychain name
	// includes its name). Done as read + delete + add through the methods above, so it also covers a move between the
	// store and the Keychain.
	if ([self routerForName:name] || [self routerForName:newName]) {
		NSString *thePassword = password ? password : [self getPasswordForName:name account:account];
		[self deletePasswordForName:name account:account];
		if (!thePassword) return;
		if ([self routerForName:newName] || ![self passwordExistsForName:newName account:newAccount]) {
			[self addPassword:thePassword forName:newName account:newAccount];
		} else {
			[self updateItemWithName:newName account:newAccount toName:newName account:newAccount password:thePassword];
		}
		return;
	}

	id<SPKeychainBackend> backend = [SPKeychain backend];
	if (backend) {
		status = [backend keychainUpdateName:name account:account toName:newName account:newAccount password:(password ? password : @"")];
		if (status == errSecDuplicateItem) {
			[backend keychainDeleteForName:newName account:newAccount];
			status = [backend keychainUpdateName:name account:account toName:newName account:newAccount password:(password ? password : @"")];
		}
		if (status != errSecSuccess) { // where the real Keychain would show its alert (tests see it through the reporter)
			SPKeychainReportErrorWithAlert(NSLocalizedString(@"Error updating Keychain item", @"error updating keychain item message"),
				[NSString stringWithFormat:NSLocalizedString(@"An error occured while trying to update the Keychain item. Repairing your Keychain might resolve this, but if it doesn't please report it to the Sequel Pro team, supplying the error code %i.", @"error updating keychain item informative message"), (int)status], NO);
		}
		return;
	}

#if !TARGET_OS_IPHONE
	// Retrieve a reference to the keychain item
	status = SecKeychainFindGenericPassword(NULL,														// Default keychain
											(UInt32)strlen([name UTF8String]), [name UTF8String],		// Service name and length
											(UInt32)strlen([account UTF8String]), [account UTF8String],	// Account name and length
											NULL, NULL,													// No password retrieval required
											&itemRef);													// The item reference

	if (status != noErr) {
		NSLog(@"Error (%i) while trying to find keychain item to edit for name: %@ account: %@", (int)status, name, account);

		SPKeychainReportError(
			NSLocalizedString(@"Error retrieving Keychain item to edit", @"error finding keychain item to edit message"),
			[NSString stringWithFormat:NSLocalizedString(@"An error occured while trying to retrieve the Keychain item you're trying to edit. Repairing your Keychain might resolve this, but if it doesn't please report it to the Sequel Pro team, supplying the error code %i.", @"error finding keychain item to edit informative message"), status]
		);
		return;
	}

	// Set up the attributes to modify
	attributes[0].tag = kSecAccountItemAttr;
	attributes[0].data = (unichar *)[newAccount UTF8String];
	attributes[0].length = (UInt32)strlen([newAccount UTF8String]);
	attributes[1].tag = kSecServiceItemAttr;
	attributes[1].data = (unichar *)[newName UTF8String];
	attributes[1].length = (UInt32)strlen([newName UTF8String]);
	attList.count = 2;
	attList.attr = attributes;

	// Amend the keychain item
	status = SecKeychainItemModifyAttributesAndData(itemRef, &attList, (UInt32)strlen([password UTF8String]), [password UTF8String]);

	if (status != noErr) {

		// An error of -25299 indicates that the keychain item is a duplicate.  As connection names include a unique ID,
		// this indicates an issue when previously altering keychain items; delete the old item and try again.
		if ((int)status == -25299) {
			[self deletePasswordForName:newName account:newAccount];
			
			return [self updateItemWithName:name account:account toName:newName account:newAccount password:password];
		}

		NSLog(@"Error (%i) while updating keychain item for name: %@ account: %@", (int)status, name, account);

		SPKeychainReportError(
			NSLocalizedString(@"Error updating Keychain item", @"error updating keychain item message"),
			[NSString stringWithFormat:NSLocalizedString(@"An error occured while trying to update the Keychain item. Repairing your Keychain might resolve this, but if it doesn't please report it to the Sequel Pro team, supplying the error code %i.", @"error updating keychain item informative message"), status]
		);
	}
#endif
}

/**
 * Retrieve the keychain item name for a supplied name and id.
 */
- (NSString *)nameForFavoriteName:(NSString *)favoriteName id:(NSString *)favoriteId
{
	// Look up the keychain name using long longs to support 64-bit > 32-bit keychain usage
	return [NSString stringWithFormat:@"Sequel Plus : %@ (%lld)", favoriteName ? favoriteName: @"", [favoriteId longLongValue]];
}

/**
 * Retrieve the keychain item account for a supplied user, host, and database - which can be nil.
 */
- (NSString *)accountForUser:(NSString *)user host:(NSString *)host database:(NSString *)database
{
	return [NSString stringWithFormat:@"%@@%@/%@", user ? user : @"", host ? host : @"", database ? database : @""];
}

/**
 * Retrieve the keychain SSH item name for a supplied name and id.
 */
- (NSString *)nameForSSHForFavoriteName:(NSString *)favoriteName id:(NSString *)favoriteId
{
	// Look up the keychain name using long longs to support 64-bit > 32-bit keychain usage
	return [NSString stringWithFormat:@"Sequel Plus SSHTunnel : %@ (%lld)", favoriteName ? favoriteName: @"", [favoriteId longLongValue]];
}

/**
 * Retrieve the keychain SSH item account for a supplied SSH user and host - which can be nil.
 */
- (NSString *)accountForSSHUser:(NSString *)theSSHUser sshHost:(NSString *)theSSHHost
{
	return [NSString stringWithFormat:@"%@@%@", theSSHUser ? theSSHUser : @"", theSSHHost ? theSSHHost : @""];
}

@end
