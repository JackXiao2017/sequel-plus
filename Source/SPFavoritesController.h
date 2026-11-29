//
//  SPFavoritesController.h
//  sequel-pro
//
//  Created by Stuart Connolly (stuconnolly.com) on November 10, 2010.
//  Copyright (c) 2010 Stuart Connolly. All rights reserved.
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

#import "SPSingleton.h"

@class SPTreeNode;

/**
 * @class SPFavoritesController SPFavoritesController.h
 *
 * @author Stuart Connolly http://stuconnolly.com/
 *
 * Connection favorites controller that provides a single point of access for managing the user's connection
 * favorites in memory and on disk.
 */
@interface SPFavoritesController : SPSingleton 
{
	SPTreeNode *favoritesTree;
	NSMutableDictionary *favoritesData;
	
	pthread_mutex_t writeLock;
	pthread_mutex_t favoritesLock;

	NSError *postgresFavoritesImportError;
}

/**
 * @property favoritesTree The current favorites tree
 */
@property (readonly) SPTreeNode *favoritesTree;

/**
 * @property favoritesData Favorites data dictionary
 */
@property (readonly) NSMutableDictionary *favoritesData;

/**
 * @property postgresFavoritesImportError Why the PostgreSQL favorites of the 2.0.0-RC builds (PostgresFavorites.plist)
 *           could not be imported into the tree at launch (the file is then left as it is), or nil
 */
@property (readonly) NSError *postgresFavoritesImportError;

+ (SPFavoritesController *)sharedFavoritesController;

- (void)saveFavorites;
- (void)saveFavoritesSynchronously;
- (void)reloadFavoritesWithSave:(BOOL)save;

// Sync (SPSyncService). Every save path posts SPFavoritesDidSaveNotification; sync's own write below doesn't.

/// The favorites section ({Name, IsExpanded, Children}, as saved) as an immutable deep copy, read on the main thread
/// (the tree is edited there) under the lock the save paths snapshot with; nil when no favorites are loaded.
- (NSDictionary *)favoritesSectionCopy;
/// When the section still equals readSection (compared on the main thread under the same lock), replaces it with
/// section, updating the tree in place (the root and section nodes stay, a favorite keeps its node when its identity
/// does, so open connection screens keep their selection), writes Favorites.plist and posts
/// SPConnectionFavoritesChangedNotification. NO = the favorites changed meanwhile; nothing written.
- (BOOL)replaceFavoritesSection:(NSDictionary *)section ifUnchangedSince:(NSDictionary *)readSection;
/// Writes the in-memory favorites synchronously when they differ from what was last written (no notification).
- (void)flushFavoritesToDisk;
/// Favorites.plist (nil when the data folder can't be found).
- (NSURL *)favoritesFileURL;
/// Tests only: called by every write before it takes the write lock (on the writing thread), so a test can hold a
/// background save. nil: none.
+ (void)setWriteHook:(void (^)(void))hook;
/// Favorites.plist's contents, read under the write lock (a save moves the file aside while it writes); nil if none.
- (NSData *)favoritesFileData;

- (SPTreeNode *)addGroupNodeWithName:(NSString *)name asChildOfNode:(SPTreeNode *)parent;
- (SPTreeNode *)addFavoriteNodeWithData:(NSMutableDictionary *)data asChildOfNode:(SPTreeNode *)parent;

- (void)removeFavoriteNode:(SPTreeNode *)node;

@end
