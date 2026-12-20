//
//  SPKeychain.h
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

#import <Foundation/Foundation.h>
#import <Security/Security.h>

/**
 * Where SPKeychain keeps favorite passwords while sync runs in "Favorites and passwords" mode (the sync store; see
 * SPSyncPasswordRouter). Names are Keychain service names, accounts Keychain accounts. Called from any thread.
 */
@protocol SPKeychainRouter <NSObject>
/// nil = no password stored for that name/account.
- (NSString *)routerPasswordForName:(NSString *)name account:(NSString *)account;
/// Stores (or replaces) the password.
- (void)routerSetPassword:(NSString *)password forName:(NSString *)name account:(NSString *)account;
- (void)routerDeletePasswordForName:(NSString *)name account:(NSString *)account;
- (BOOL)routerHasPasswordForName:(NSString *)name account:(NSString *)account;
@end

/**
 * The Keychain calls SPKeychain makes, replaceable so tests run against an in-memory store and never touch the real
 * Keychain. Statuses are Security framework OSStatus values.
 */
@protocol SPKeychainBackend <NSObject>
- (OSStatus)keychainCopyPassword:(NSString **)password forName:(NSString *)name account:(NSString *)account allowUI:(BOOL)allowUI;
- (BOOL)keychainItemExistsForName:(NSString *)name account:(NSString *)account;
- (OSStatus)keychainAddPassword:(NSString *)password forName:(NSString *)name account:(NSString *)account label:(NSString *)label;
- (OSStatus)keychainDeleteForName:(NSString *)name account:(NSString *)account;
- (OSStatus)keychainUpdateName:(NSString *)name account:(NSString *)account toName:(NSString *)newName account:(NSString *)newAccount password:(NSString *)password;
@end

__attribute__((visibility("default")))
@interface SPKeychain : NSObject

/// While a router is set, every add/get/delete/exists/update of a routed name (see +routesName:) uses the router and
/// never the Keychain; other names still go to the Keychain. nil removes it. Retained.
+ (void)setRouter:(id<SPKeychainRouter>)router;
+ (id<SPKeychainRouter>)router;
/// Favorite passwords and SSH key passphrases: names starting with "Sequel Plus " (which includes
/// "Sequel Plus (PostgreSQL) ") — but not the sync account's own "Sequel Plus Sync" item — and the service "SSH".
+ (BOOL)routesName:(NSString *)name;

/// Tests only: replaces the real Keychain (nil restores it). Retained.
+ (void)setBackend:(id<SPKeychainBackend>)backend;
/// Tests only: receives (title, message) instead of the error alert -updateItemWithName:… shows on a failure (nil: the alert).
+ (void)setErrorReporter:(void (^)(NSString *title, NSString *message))reporter;

/// Ignores the router: this instance always talks to the Keychain (migration and write-back use it). Default NO.
@property (nonatomic) BOOL bypassesRouter;

/// Runs block with Keychain user interaction switched off (SecKeychainSetUserInteractionAllowed — process-wide, so
/// other threads' Keychain calls can't prompt meanwhile either), restoring the previous setting afterwards. Brackets
/// are serialised; nesting is fine.
- (void)performWithoutUserInteraction:(void (^)(void))block;

/// Reads the Keychain item without any Keychain UI: inside -performWithoutUserInteraction: (legacy file-keychain items,
/// which favorite items are, ignore kSecUseAuthenticationUIFail) and with kSecUseAuthenticationUIFail (data-protection
/// items). An item this build may not read without asking (made by a differently signed build) fails with
/// errSecInteractionNotAllowed / errSecAuthFailed instead of prompting. Never routed. status may be NULL.
- (NSString *)passwordSilentlyForName:(NSString *)name account:(NSString *)account status:(OSStatus *)status;
#if !TARGET_OS_IPHONE
/// The same, searching only the given keychain (tests use a temporary keychain file); NULL = the default search list.
- (NSString *)passwordSilentlyForName:(NSString *)name account:(NSString *)account keychain:(SecKeychainRef)keychain status:(OSStatus *)status;
#endif

/// Renames an item to newName/newAccount and sets its password, with no UI of any kind: never an alert, and no Keychain
/// prompt when called inside -performWithoutUserInteraction:. Never routed; safe off the main thread (sync uses it).
/// Returns the Security status (errSecSuccess when moved); the caller decides what a failure means.
- (OSStatus)moveItemSilentlyWithName:(NSString *)name account:(NSString *)account toName:(NSString *)newName account:(NSString *)newAccount password:(NSString *)password;

/// Adds an item (an existing one is left alone: errSecDuplicateItem) with no UI of any kind: never an alert. Never
/// routed; safe off the main thread (sync's write-back uses it). Returns the Security status.
- (OSStatus)addPasswordSilently:(NSString *)password forName:(NSString *)name account:(NSString *)account withLabel:(NSString *)label;

- (void)addPassword:(NSString *)password forName:(NSString *)name account:(NSString *)account;
- (void)addPassword:(NSString *)password forName:(NSString *)name account:(NSString *)account withLabel:(NSString *)label;
- (NSString *)getPasswordForName:(NSString *)name account:(NSString *)account;
- (void)deletePasswordForName:(NSString *)name account:(NSString *)account;
- (BOOL)passwordExistsForName:(NSString *)name account:(NSString *)account;
- (void)updateItemWithName:(NSString *)name account:(NSString *)account toPassword:(NSString *)password;
- (void)updateItemWithName:(NSString *)name account:(NSString *)account toName:(NSString *)newName account:(NSString *)newAccount password:(NSString *)password;

- (NSString *)nameForFavoriteName:(NSString *)favoriteName id:(NSString *)favoriteId;
- (NSString *)accountForUser:(NSString *)user host:(NSString *)host database:(NSString *)database;
- (NSString *)nameForSSHForFavoriteName:(NSString *)favoriteName id:(NSString *)favoriteId;
- (NSString *)accountForSSHUser:(NSString *)SSHUser sshHost:(NSString *)SSHHost;

@end
