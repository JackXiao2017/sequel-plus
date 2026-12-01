#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, SPPostgresConnectionType) {
	SPPostgresTCPIPConnection = 0,
	SPPostgresSocketConnection = 1,
	SPPostgresSSHConnection = 2
};

/**
 * A saved PostgreSQL connection. Passwords are never stored here; they live in the
 * Keychain under names starting with "Sequel Plus (PostgreSQL)". Saved in the favorites tree
 * (Favorites.plist) through SPPostgresFavoriteNode.
 */
__attribute__((visibility("default")))
@interface SPPostgresFavorite : NSObject <NSCopying>

@property (nonatomic, copy) NSString *favoriteID;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, assign) NSInteger colorIndex;
/// A production connection: a PRODUCTION badge in the favorites list, a red tab and a PRODUCTION band in the window.
@property (nonatomic, assign) BOOL production;
@property (nonatomic, assign) SPPostgresConnectionType type;
@property (nonatomic, copy) NSString *host;
@property (nonatomic, assign) NSUInteger port;
@property (nonatomic, copy) NSString *user;
@property (nonatomic, copy) NSString *database;
@property (nonatomic, copy) NSString *socketPath;
@property (nonatomic, assign) BOOL useSSL;
/// The tab's database selector lists every database the user can connect to (YES, the default), or only the
/// connection's database (NO).
@property (nonatomic, assign) BOOL showAllDatabases;
@property (nonatomic, copy) NSString *sslCACertPath;
@property (nonatomic, copy) NSString *sslCertPath;
@property (nonatomic, copy) NSString *sslKeyPath;
@property (nonatomic, copy) NSString *sshHost;
@property (nonatomic, copy) NSString *sshUser;
@property (nonatomic, assign) NSUInteger sshPort;
@property (nonatomic, copy) NSString *sshKeyPath;
/// No SSH key (a password only): saved as "sshNoKey" = 1 (only when on), synced with Sequel Plus for Android.
@property (nonatomic, assign) BOOL sshNoKey;

- (NSDictionary *)dictionaryRepresentation;
+ (instancetype)favoriteWithDictionary:(NSDictionary *)dictionary;

- (NSString *)keychainName;
- (NSString *)keychainAccount;
- (NSString *)sshKeychainName;
- (NSString *)sshKeychainAccount;

@end
