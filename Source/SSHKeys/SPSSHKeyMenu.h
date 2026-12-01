//
//  SPSSHKeyMenu.h
//  Sequel Plus
//
//  The connection editor's SSH Key pop-up (as Sequel Plus for Android's key pop-up): Default Keys, No SSH key, the
//  Default Keys and the Other Keys of Settings ▸ SSH Keys by name (never their location), and Manage SSH Keys…. A key
//  file is never chosen here: keys are added in Settings ▸ SSH Keys.
//

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, SPSSHKeyMenuTag) {
	SPSSHKeyMenuDefaultKeys = 1, // no key file: the Default Keys, then ssh's own keys and the ssh-agent
	SPSSHKeyMenuKeyFile,         // representedObject: the key's path
	SPSSHKeyMenuNoKey,           // no key at all: a password only
	SPSSHKeyMenuManageKeys,      // opens Settings ▸ SSH Keys
};

__attribute__((visibility("default")))
@interface SPSSHKeyMenu : NSObject

/// The menu. A selected key that isn't in either list (a file elsewhere) is listed too, marked "not in SSH Keys"; a key
/// whose file is gone is marked "missing". Every item sends action to target (tags: SPSSHKeyMenuTag).
+ (NSMenu *)menuWithDefaultKeys:(NSArray<NSString *> *)defaultKeys otherKeys:(NSArray<NSString *> *)otherKeys
                selectedKeyPath:(nullable NSString *)selected noKey:(BOOL)noKey target:(nullable id)target action:(SEL)action;

/// The item for the choice: No SSH key (noKey), the selected key's, else Default Keys.
+ (nullable NSMenuItem *)itemInMenu:(NSMenu *)menu forSelectedKeyPath:(nullable NSString *)selected noKey:(BOOL)noKey;

@end

NS_ASSUME_NONNULL_END
