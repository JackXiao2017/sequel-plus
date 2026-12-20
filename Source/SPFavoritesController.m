//
//  SPFavoritesController.m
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

#import "SPFavoritesController.h"
#import "SPFavoriteNode.h"
#import "SPTreeNode.h"
#import "SPGroupNode.h"
#import "SPThreadAdditions.h"
#import "SPPostgresFavoriteNode.h"
#import "SPPostgresFavoritesImport.h"
#import "pthread.h"

static SPFavoritesController *sharedFavoritesController = nil;
static void (^SPFavoritesWriteHook)(void) = nil;

@interface SPFavoritesController ()

- (void)_loadFavorites;
- (void)_constructFavoritesTree;
- (void)_saveFavoritesData:(NSDictionary *)data;
- (void)_saveFavoritesSnapshot:(NSDictionary *)snapshot;
- (BOOL)_writeFavoritesData:(NSDictionary *)data;
- (BOOL)_writeFavoritesData:(NSDictionary *)data sequence:(unsigned long long)sequence;
- (void)_postDidSave;
- (SPTreeNode *)_sectionNode;
- (void)_replaceChildrenOfSection:(SPTreeNode *)sectionNode withSection:(NSDictionary *)section;
- (void)_importLegacyPostgresFavorites;
- (void)_addNode:(SPTreeNode *)node asChildOfNode:(SPTreeNode *)parent;

- (SPTreeNode *)_constructBranchForNodeData:(NSDictionary *)nodeData;
- (SPTreeNode *)_addFavoriteNodeWithData:(NSMutableDictionary *)data asChildOfNode:(SPTreeNode *)parent;
@end

@implementation SPFavoritesController
{
	// Every write carries the sequence number of its snapshot (taken under favoritesLock); a write older than the last
	// one written is dropped, so a background save of an earlier snapshot can't overwrite a later one (e.g. sync's).
	unsigned long long saveSequence;
	unsigned long long writtenSequence;
	NSDictionary *lastWrittenSection;
}

@synthesize favoritesTree;
@synthesize favoritesData;
@synthesize postgresFavoritesImportError;

#pragma mark -
#pragma mark Initialisation

+ (id)allocWithZone:(NSZone *)zone
{    
    @synchronized(self) {
		return [[self sharedFavoritesController] retain]; 
    }
	
	return nil;    
}

- (id)init
{
    if ((self = [super init])) {
		
		favoritesTree = nil;
		favoritesData = nil;
		
		pthread_mutex_init(&writeLock, NULL);
		pthread_mutex_init(&favoritesLock, NULL);
		
        [self _loadFavorites];
		[self _constructFavoritesTree];

		// PostgreSQL favorites of the 2.0.0-RC builds (their own file) join the tree once
		[self _importLegacyPostgresFavorites];
    }
    
    return self;
}

#pragma mark -

/**
 * Returns the shared favorites controller.
 *
 * @return The shared controller instance.
 */
+ (SPFavoritesController *)sharedFavoritesController
{
    @synchronized(self) {
        if (sharedFavoritesController == nil) {
            sharedFavoritesController = [[super allocWithZone:NULL] init];
        }
    }
    
    return sharedFavoritesController;
}

#pragma mark -
#pragma mark Favorites data handling

/**
 * Saves the current favorites dictionary in memory to disk. Note that the current favorites data file is moved
 * rather than overwritten in the event that we can't write the new file, the original can simply be restored.
 * This method also does a lot of error checking to ensure we don't lose the user's favorites data.
 * Saves the data in the background so any UI tasks can stay responsive.
 */
- (void)saveFavorites
{
	pthread_mutex_lock(&favoritesLock);

	NSDictionary *snapshot = @{@"data": [[[favoritesTree childNodes] objectAtIndex:0] dictionaryRepresentation], @"sequence": @(++saveSequence)};

	[NSThread detachNewThreadWithName:@"SPFavoritesController background favorite save task"
	                           target:self
                             selector:@selector(_saveFavoritesSnapshot:) 
                               object:snapshot];

	pthread_mutex_unlock(&favoritesLock);

	[self _postDidSave];
}

/**
 * Save the current favorites dictionary in memory to disk, in the foreground, in a blocking manner.
 */
- (void)saveFavoritesSynchronously
{
	pthread_mutex_lock(&favoritesLock);
	NSDictionary *data = [[[[favoritesTree childNodes] objectAtIndex:0] dictionaryRepresentation] retain];
	unsigned long long sequence = ++saveSequence;
	pthread_mutex_unlock(&favoritesLock);

	@autoreleasepool {
		[self _writeFavoritesData:data sequence:sequence];
	}
	[data release];

	[self _postDidSave];
}

/**
 * Reloads the favorites data from disk with the option to save before doing so.
 *
 * @param save Indicates whether the current favorites data in memory should be saved to disk before being
 *             reloaded. Specifying NO effectively discards any changes since the last save operation.
 */
- (void)reloadFavoritesWithSave:(BOOL)save
{
	if (save) [self saveFavorites];
	
	if (favoritesData) {
		[self _loadFavorites];
		[self _constructFavoritesTree];
	}
}

#pragma mark -
#pragma mark Sync

- (NSDictionary *)favoritesSectionCopy
{
	__block NSDictionary *copy = nil;

	void (^read)(void) = ^{
		pthread_mutex_lock(&favoritesLock);
		SPTreeNode *section = [self _sectionNode];
		if (section) {
			NSDictionary *representation = [section dictionaryRepresentation];
			copy = (NSDictionary *)CFPropertyListCreateDeepCopy(kCFAllocatorDefault, (CFPropertyListRef)representation, kCFPropertyListImmutable);
			if (!copy) copy = [representation copy];
		}
		pthread_mutex_unlock(&favoritesLock);
	};

	if ([NSThread isMainThread]) read(); else dispatch_sync(dispatch_get_main_queue(), read);

	return [copy autorelease];
}

- (BOOL)replaceFavoritesSection:(NSDictionary *)section ifUnchangedSince:(NSDictionary *)readSection
{
	if (![section isKindOfClass:[NSDictionary class]]) return NO;

	__block BOOL replaced = NO;

	// On the main thread, where the favorites are edited, so no edit can slip between the comparison and the write
	void (^replace)(void) = ^{
		pthread_mutex_lock(&favoritesLock);

		SPTreeNode *sectionNode = [self _sectionNode];
		NSDictionary *current = sectionNode ? [sectionNode dictionaryRepresentation] : nil;

		if (!sectionNode || !(current == readSection || [current isEqual:readSection])) {
			pthread_mutex_unlock(&favoritesLock);
			return;
		}

		[self _replaceChildrenOfSection:sectionNode withSection:section];

		NSDictionary *data = [[sectionNode dictionaryRepresentation] retain];
		unsigned long long sequence = ++saveSequence;

		pthread_mutex_unlock(&favoritesLock);

		replaced = YES;

		@autoreleasepool {
			[self _writeFavoritesData:data sequence:sequence];
		}
		[data release];

		[[NSNotificationCenter defaultCenter] postNotificationName:SPConnectionFavoritesChangedNotification object:self];
	};

	if ([NSThread isMainThread]) replace(); else dispatch_sync(dispatch_get_main_queue(), replace);

	return replaced;
}

- (void)flushFavoritesToDisk
{
	void (^flush)(void) = ^{
		pthread_mutex_lock(&favoritesLock);
		SPTreeNode *sectionNode = [self _sectionNode];
		NSDictionary *data = sectionNode ? [[sectionNode dictionaryRepresentation] retain] : nil;
		unsigned long long sequence = ++saveSequence;
		pthread_mutex_unlock(&favoritesLock);

		if (!data) return;

		pthread_mutex_lock(&writeLock);
		BOOL unchanged = lastWrittenSection && [lastWrittenSection isEqual:data];
		pthread_mutex_unlock(&writeLock);

		if (!unchanged) {
			@autoreleasepool {
				[self _writeFavoritesData:data sequence:sequence];
			}
		}
		[data release];
	};

	if ([NSThread isMainThread]) flush(); else dispatch_sync(dispatch_get_main_queue(), flush);
}

- (NSURL *)favoritesFileURL
{
	NSError *error = nil;
	NSString *dataPath = [[NSFileManager defaultManager] applicationSupportDirectoryForSubDirectory:SPDataSupportFolder error:&error];

	if (!dataPath || error) return nil;

	return [NSURL fileURLWithPath:[dataPath stringByAppendingPathComponent:SPFavoritesDataFile]];
}

+ (void)setWriteHook:(void (^)(void))hook
{
	@synchronized ([SPFavoritesController class]) {
		void (^copy)(void) = [hook copy];
		[SPFavoritesWriteHook release];
		SPFavoritesWriteHook = copy;
	}
}

- (NSData *)favoritesFileData
{
	NSURL *url = [self favoritesFileURL];

	if (!url) return nil;

	pthread_mutex_lock(&writeLock);
	NSData *data = [[NSData alloc] initWithContentsOfURL:url];
	pthread_mutex_unlock(&writeLock);

	return [data autorelease];
}

/**
 * The FAVORITES section node (the root's first child), or nil.
 */
- (SPTreeNode *)_sectionNode
{
	NSArray *sections = [favoritesTree childNodes];

	return [sections count] ? [sections objectAtIndex:0] : nil;
}

/**
 * The identity of a favorite's node ("mysql:<id>" / "postgresql:<uuid>", as sync's local keys), or nil for a group.
 */
static NSString *SPFavoritesNodeIdentity(SPTreeNode *node)
{
	if ([node isGroup]) return nil;

	id object = [node representedObject];

	if ([object isKindOfClass:[SPPostgresFavoriteNode class]]) {
		NSString *uuid = [[object favoritesDictionary] objectForKey:SPPostgresFavoriteUUIDKey];
		return [uuid isKindOfClass:[NSString class]] && [uuid length] ? [@"postgresql:" stringByAppendingString:uuid] : nil;
	}
	if ([object isKindOfClass:[SPFavoriteNode class]]) {
		id identity = [[object nodeFavorite] objectForKey:SPFavoriteIDKey];
		if ([identity isKindOfClass:[NSNumber class]]) return [@"mysql:" stringByAppendingString:[identity stringValue]];
		if ([identity isKindOfClass:[NSString class]] && [identity length]) return [@"mysql:" stringByAppendingString:identity];
	}

	return nil;
}

/**
 * Puts the old node of each favorite (by identity) in place of its newly built node, with the new contents.
 */
static void SPFavoritesReuseLeaves(NSMutableArray *nodes, NSMutableDictionary *oldLeaves)
{
	for (NSUInteger i = 0; i < [nodes count]; i++)
	{
		SPTreeNode *node = [nodes objectAtIndex:i];

		if ([node isGroup]) {
			SPFavoritesReuseLeaves([node mutableChildNodes], oldLeaves);
			continue;
		}

		NSString *identity = SPFavoritesNodeIdentity(node);
		SPTreeNode *old = identity ? [oldLeaves objectForKey:identity] : nil;

		if (!old || [[old representedObject] class] != [[node representedObject] class]) continue;

		if ([[old representedObject] isKindOfClass:[SPPostgresFavoriteNode class]]) {
			[(SPPostgresFavoriteNode *)[old representedObject] takeContentsOfNode:[node representedObject]];
		}
		else {
			[(SPFavoriteNode *)[old representedObject] setNodeFavorite:[(SPFavoriteNode *)[node representedObject] nodeFavorite]];
		}

		[old retain];
		[oldLeaves removeObjectForKey:identity];
		if ([old parentNode]) [[[old parentNode] mutableChildNodes] removeObjectIdenticalTo:old];
		[nodes replaceObjectAtIndex:i withObject:old];
		[old release];
	}
}

/**
 * Rebuilds the section's children from a section dictionary, keeping the section node and the favorites' nodes.
 */
- (void)_replaceChildrenOfSection:(SPTreeNode *)sectionNode withSection:(NSDictionary *)section
{
	NSMutableDictionary *oldLeaves = [NSMutableDictionary dictionary];

	for (SPTreeNode *node in [sectionNode descendants])
	{
		NSString *identity = SPFavoritesNodeIdentity(node);

		if (identity && ![oldLeaves objectForKey:identity]) [oldLeaves setObject:node forKey:identity];
	}

	NSMutableArray *children = [NSMutableArray array];

	for (NSDictionary *child in [section objectForKey:SPFavoriteChildrenKey])
	{
		if (![child isKindOfClass:[NSDictionary class]]) continue;

		SPTreeNode *node = [self _constructBranchForNodeData:child];

		if (node) [children addObject:node];
	}

	SPFavoritesReuseLeaves(children, oldLeaves);

	[(SPGroupNode *)[sectionNode representedObject] setNodeIsExpanded:[[section objectForKey:SPFavoritesGroupIsExpandedKey] boolValue]];

	[[sectionNode mutableChildNodes] removeAllObjects];
	[[sectionNode mutableChildNodes] addObjectsFromArray:children];
}

/**
 * Posts SPFavoritesDidSaveNotification on the main thread.
 */
- (void)_postDidSave
{
	if ([NSThread isMainThread]) {
		[[NSNotificationCenter defaultCenter] postNotificationName:SPFavoritesDidSaveNotification object:self];
	}
	else {
		dispatch_async(dispatch_get_main_queue(), ^{
			[[NSNotificationCenter defaultCenter] postNotificationName:SPFavoritesDidSaveNotification object:self];
		});
	}
}

#pragma mark -
#pragma mark Favorites interaction

/**
 * Adds a new group node with the supplied name to the children of the supplied parent node.
 *
 * @param name   The name of the new group
 * @param parent 
 *
 * @return The node instance that was created and added
 */
- (SPTreeNode *)addGroupNodeWithName:(NSString *)name asChildOfNode:(SPTreeNode *)parent
{	
	SPTreeNode *node = [SPTreeNode treeNodeWithRepresentedObject:[SPGroupNode groupNodeWithName:name]];
		
	[node setIsGroup:YES];
	
	[self _addNode:node asChildOfNode:parent];

	[self saveFavorites];
	[[NSNotificationCenter defaultCenter] postNotificationName:SPConnectionFavoritesChangedNotification object:self];
	
	return node;
}

/**
 * Adds a new favorite node with the supplied data to the children of the supplied parent node.
 *
 * @param data   The data for the new favorite
 * @param 
 *
 * @return The node instance that was created and added
 */
- (SPTreeNode *)addFavoriteNodeWithData:(NSMutableDictionary *)data asChildOfNode:(SPTreeNode *)parent
{
	SPTreeNode *node = [self _addFavoriteNodeWithData:data asChildOfNode:parent];

	[self saveFavorites];
	[[NSNotificationCenter defaultCenter] postNotificationName:SPConnectionFavoritesChangedNotification object:self];

	return node;
}

/**
 * Inner recursive variant of the method above
 */
- (SPTreeNode *)_addFavoriteNodeWithData:(NSMutableDictionary *)data asChildOfNode:(SPTreeNode *)parent
{
	id object;
	NSArray *childs = nil;

	// MySQL favorites only (e.g. favorites import): a PostgreSQL favorite dictionary is not added
	if ([SPPostgresFavoriteNode isPostgresFavoriteDictionary:data]) return nil;

	//if it has "Children" it must be a group node, otherwise assume favorite node
	if ([data objectForKey:SPFavoriteChildrenKey]) {
		object = [SPGroupNode groupNodeWithDictionary:data];
		childs = [data objectForKey:SPFavoriteChildrenKey];
	}
	else {
		object = [SPFavoriteNode favoriteNodeWithDictionary:data];
	}
	
	SPTreeNode *node = [SPTreeNode treeNodeWithRepresentedObject:object];
	
	[self _addNode:node asChildOfNode:parent];
	
	//also add the children
	if(childs) {
		for (NSMutableDictionary *childData in childs) {
			[self _addFavoriteNodeWithData:childData asChildOfNode:node];
		}
	}

	return node;
}

/**
 * Removes the supplied favorite node by asking the root node to remove it from it's children (i.e. the
 * entire tree is searched.
 *
 * @param The node to be removed
 */
- (void)removeFavoriteNode:(SPTreeNode *)node
{	
	[favoritesTree removeObjectFromChildren:node];
	
	// Save data to disk
	[self saveFavorites];

	[[NSNotificationCenter defaultCenter] postNotificationName:SPConnectionFavoritesChangedNotification object:self];
}

#pragma mark -
#pragma mark Private API

/**
 * Attempts to load the users connection favorites from ~/Library/Application Support/Sequel Pro/Data/Favorites.plist
 * If the 'Data' directory doesn't already exist it will be created, as well as an empty favorites plist.
 */
- (void)_loadFavorites
{
	pthread_mutex_lock(&favoritesLock);
	
	NSError *error = nil;
	NSFileManager *fileManager = [NSFileManager defaultManager];
	
	if (favoritesData) SPClear(favoritesData);
	
	NSString *dataPath = [fileManager applicationSupportDirectoryForSubDirectory:SPDataSupportFolder error:&error];
	
	if (error) {
		NSLog(@"Error retrieving data directory path: %@", [error localizedDescription]);
		goto end_cleanup;
	}
	
	NSString *favoritesFile = [dataPath stringByAppendingPathComponent:SPFavoritesDataFile];
	
	// If the favorites data file already exists use it, otherwise create an empty one
	if ([fileManager fileExistsAtPath:favoritesFile]) {
		favoritesData = [[NSMutableDictionary alloc] initWithContentsOfFile:favoritesFile];
	}
	else {
		NSMutableDictionary *newFavorites = [NSMutableDictionary dictionaryWithObject:[NSMutableDictionary dictionaryWithObjectsAndKeys:NSLocalizedString(@"Favorites", @"favorites label"), SPFavoritesGroupNameKey, @[], SPFavoriteChildrenKey, nil] forKey:SPFavoritesRootKey];
		
		error = nil;
		
		NSData *plistData = [NSPropertyListSerialization dataWithPropertyList:newFavorites
																	   format:NSPropertyListXMLFormat_v1_0
																	  options:0
																		error:&error];
		if (error) {
			NSLog(@"Error converting default favorites data to plist format: %@", error);
			goto end_cleanup;
		}
		else if (plistData) {
			[plistData writeToFile:favoritesFile options:NSAtomicWrite error:&error];
			
			if (error) {
				NSLog(@"Error writing default favorites data: %@", error);
			}
		}
		
		favoritesData = newFavorites;
	}

end_cleanup:
	pthread_mutex_unlock(&favoritesLock);
}

/**
 * Constructs the favorites tree by initialising an instance of SPFavoriteNode for every favorite and group.
 */
- (void)_constructFavoritesTree
{
	pthread_mutex_lock(&favoritesLock);
	
	if (!favoritesData) {
		pthread_mutex_unlock(&favoritesLock);
		return;
	}
		
	NSDictionary *root = [favoritesData objectForKey:SPFavoritesRootKey];
	
	SPGroupNode *rootGroupNode = [[SPGroupNode alloc] init];
	SPGroupNode *favoritesGroupNode = [[SPGroupNode alloc] initWithName:[[root objectForKey:SPFavoritesGroupNameKey] uppercaseString]];
	
	[favoritesGroupNode setNodeIsExpanded:[[root objectForKey:SPFavoritesGroupIsExpandedKey] boolValue]];
	
	SPTreeNode *rootNode = [[SPTreeNode alloc] initWithRepresentedObject:rootGroupNode];
	SPTreeNode *favoritesNode = [[SPTreeNode alloc] initWithRepresentedObject:favoritesGroupNode];
		
	[rootNode setIsGroup:YES];
	[favoritesNode setIsGroup:YES];
	
	for (NSDictionary *favorite in [root objectForKey:SPFavoriteChildrenKey])
	{
		SPTreeNode *node = [self _constructBranchForNodeData:favorite];
				
		if (node) [[favoritesNode mutableChildNodes] addObject:node];
	}
	
	[[rootNode mutableChildNodes] addObject:favoritesNode];
	
	[rootGroupNode release];
	[favoritesGroupNode release];
	[favoritesNode release];
	
	favoritesTree = rootNode;
		
	pthread_mutex_unlock(&favoritesLock);
}

/**
 * Constructs the tree branch for the supplied favorites data. Note that depending on the contents of the 
 * branch (i.e. does it contain any groups and their depth) this method will recursively call itself.
 *
 * @param nodeData The favorites data dictionary
 *
 * @return The root node of the branch
 */
- (SPTreeNode *)_constructBranchForNodeData:(NSDictionary *)nodeData
{
	id node = nil;
	SPTreeNode *treeNode = nil;
		
	if ([nodeData objectForKey:SPFavoritesGroupNameKey] && [nodeData objectForKey:SPFavoriteChildrenKey]) {
		
		node = [[SPGroupNode alloc] initWithName:[nodeData objectForKey:SPFavoritesGroupNameKey]];
		
		[node setNodeIsExpanded:[[nodeData objectForKey:SPFavoritesGroupIsExpandedKey] boolValue]];
		
		treeNode = [[SPTreeNode alloc] initWithRepresentedObject:node];
		
		[node release];
		
		[treeNode setIsGroup:YES];
				
		for (NSDictionary *favorite in [nodeData objectForKey:SPFavoriteChildrenKey])
		{
			SPTreeNode *innerNode = [self _constructBranchForNodeData:favorite];
			
			if (innerNode) [[treeNode mutableChildNodes] addObject:innerNode];
		}
	}
	else if ([SPPostgresFavoriteNode isPostgresFavoriteDictionary:nodeData]) {
		// A PostgreSQL favorite: a leaf like a MySQL favorite, represented by an SPPostgresFavoriteNode
		return [SPPostgresFavoriteNode treeNodeWithFavoritesDictionary:nodeData];
	}
	else {
		node = [[SPFavoriteNode alloc] initWithDictionary:[NSMutableDictionary dictionaryWithDictionary:nodeData]];
		
		treeNode = [[SPTreeNode alloc] initWithRepresentedObject:node];
		
		[node release];
	}
		
	return [treeNode autorelease];
}

/**
 * Saves the supplied favorites data to disk on a background thread.
 *
 * @param data The raw plist data (serialized NSDictionary) to be saved 
 */
- (void)_saveFavoritesData:(NSDictionary *)data
{
	@autoreleasepool {
		[self _writeFavoritesData:data];
	}
}

/**
 * Background save of a snapshot {data, sequence} taken by -saveFavorites.
 */
- (void)_saveFavoritesSnapshot:(NSDictionary *)snapshot
{
	@autoreleasepool {
		[self _writeFavoritesData:[snapshot objectForKey:@"data"] sequence:[[snapshot objectForKey:@"sequence"] unsignedLongLongValue]];
	}
}

/**
 * Writes the supplied favorites data to disk (see -_saveFavoritesData:).
 *
 * @return YES when the favorites file was written
 */
- (BOOL)_writeFavoritesData:(NSDictionary *)data
{
	pthread_mutex_lock(&favoritesLock);
	unsigned long long sequence = ++saveSequence;
	pthread_mutex_unlock(&favoritesLock);

	return [self _writeFavoritesData:data sequence:sequence];
}

- (BOOL)_writeFavoritesData:(NSDictionary *)data sequence:(unsigned long long)sequence
{
	BOOL written = NO;

	void (^hook)(void) = nil;
	@synchronized ([SPFavoritesController class]) { hook = [[SPFavoritesWriteHook retain] autorelease]; }
	if (hook) hook();

	@autoreleasepool {
		pthread_mutex_lock(&writeLock);

		if (!favoritesTree) {
			goto end_cleanup;
		}

		// A later snapshot was written already: this older one would undo it
		if (sequence < writtenSequence) {
			written = YES;
			goto end_cleanup;
		}

		NSError *error = nil;

		// Before starting the file actions, attempt to create a dictionary
		// from the current favourites tree and convert it to a dictionary representation
		// to create the plist data.  This is done before file changes as it can sometimes
		// be terminated during shutdown.
		NSDictionary *dictionary = @{SPFavoritesRootKey : data};

		NSData *plistData = [NSPropertyListSerialization dataWithPropertyList:dictionary
		                                                               format:NSPropertyListXMLFormat_v1_0
		                                                              options:0
		                                                                error:&error];
		if (error) {
			NSLog(@"Error converting favorites data to plist format: %@", error);
			goto end_cleanup;
		}

		NSFileManager *fileManager = [NSFileManager defaultManager];

		NSString *dataPath = [fileManager applicationSupportDirectoryForSubDirectory:SPDataSupportFolder error:&error];

		if (error) {
			NSLog(@"Error retrieving data directory path: %@", [error localizedDescription]);
			goto end_cleanup;
		}

		NSString *favoritesFile = [dataPath stringByAppendingPathComponent:SPFavoritesDataFile];
		NSString *favoritesBackupFile = [dataPath stringByAppendingPathComponent:[NSString stringWithNewUUID]];

		// If the favorites data file already exists, attempt to move it to keep as a backup
		if ([fileManager fileExistsAtPath:favoritesFile]) {
			[fileManager moveItemAtPath:favoritesFile toPath:favoritesBackupFile error:&error];
		}

		if (error) {
			NSLog(@"Unable to backup (move) existing favorites data file during save. Deleting instead: %@", [error localizedDescription]);

			error = nil;

			// We can't move it so try and delete it
			if (![fileManager removeItemAtPath:favoritesFile error:&error] && error) {
				NSLog(@"Unable to delete existing favorites data file during save. Something is wrong, permissions perhaps: %@", [error localizedDescription]);
				goto end_cleanup;
			}
		}

		// Write the converted data to the favourites file
		[plistData writeToFile:favoritesFile options:NSAtomicWrite error:&error];

		if (error) {
			NSLog(@"Error writing favorites data. Restoring backup if available: %@", [error localizedDescription]);

			// Restore the original data file
			error = nil;

			[fileManager moveItemAtPath:favoritesBackupFile toPath:favoritesFile error:&error];

			if (error) {
				NSLog(@"Could not restore backup; favorites.plist left renamed as %@ due to error (%@)", favoritesBackupFile, [error localizedDescription]);
			}
		}
		else {
			// Remove the original backup
			[fileManager removeItemAtPath:favoritesBackupFile error:NULL];

			written = YES;

			writtenSequence = sequence;
			[lastWrittenSection release];
			lastWrittenSection = [data copy];
		}

end_cleanup:
		pthread_mutex_unlock(&writeLock);
	}

	return written;
}

/**
 * Puts the PostgreSQL favorites of the 2.0.0-RC builds (PostgresFavorites.plist in the data folder) into the tree,
 * where those builds displayed them, and saves it (see SPPostgresFavoritesImport). A file that can't be read is
 * left as it is: postgresFavoritesImportError says why.
 */
- (void)_importLegacyPostgresFavorites
{
	NSError *error = nil;
	NSString *dataPath = [[NSFileManager defaultManager] applicationSupportDirectoryForSubDirectory:SPDataSupportFolder error:&error];

	if (!dataPath || error) return;

	SPTreeNode *section = [[favoritesTree childNodes] count] ? [[favoritesTree childNodes] objectAtIndex:0] : nil;

	error = nil;

	BOOL imported = [SPPostgresFavoritesImport importFavoritesInDataFolder:[NSURL fileURLWithPath:dataPath isDirectory:YES]
	                                                          intoSection:section
	                                                                 save:^BOOL{ return [self _writeFavoritesData:[section dictionaryRepresentation]]; }
	                                                        importedCount:NULL
	                                                                error:&error];

	if (postgresFavoritesImportError) SPClear(postgresFavoritesImportError);

	if (!imported) {
		NSLog(@"PostgreSQL favorites could not be imported: %@", [error localizedDescription]);
		postgresFavoritesImportError = [error retain];
	}
}

/**
 * Adds the supplied node to the children of the supplied parent and saves the tree to disk.
 *
 * @param node    The node to be added
 * @param asChild 
 */
- (void)_addNode:(SPTreeNode *)node asChildOfNode:(SPTreeNode *)parent
{
	if (parent) {
		[[parent mutableChildNodes] addObject:node];
	}
	else {
		[[[[favoritesTree mutableChildNodes] objectAtIndex:0] mutableChildNodes] addObject:node];
	}
}

#pragma mark -

- (void)dealloc
{
	if (favoritesTree) SPClear(favoritesTree);
	if (favoritesData) SPClear(favoritesData);
	if (postgresFavoritesImportError) SPClear(postgresFavoritesImportError);
	if (lastWrittenSection) SPClear(lastWrittenSection);
	
	pthread_mutex_destroy(&writeLock);
	pthread_mutex_destroy(&favoritesLock);
	
	[super dealloc];
}

@end
