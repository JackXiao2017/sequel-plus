//
//  SPSSHKeyMenu.m
//  Sequel Plus
//

#import "SPSSHKeyMenu.h"

static NSString *SPSSHKeyStandard(NSString *path) { return [[path stringByExpandingTildeInPath] stringByStandardizingPath]; }

@implementation SPSSHKeyMenu

+ (NSMenu *)menuWithDefaultKeys:(NSArray<NSString *> *)defaultKeys otherKeys:(NSArray<NSString *> *)otherKeys
                selectedKeyPath:(NSString *)selected noKey:(BOOL)noKey target:(id)target action:(SEL)action
{
	NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
	menu.autoenablesItems = NO;
	NSMenuItem *(^add)(NSString *, SPSSHKeyMenuTag) = ^NSMenuItem *(NSString *title, SPSSHKeyMenuTag tag) {
		NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:@""];
		item.target = target;
		item.tag = tag;
		[menu addItem:item];
		return item;
	};
	NSMutableArray *listed = [NSMutableArray array];
	void (^addKeys)(NSArray *) = ^(NSArray *paths) {
		if (!paths.count) return;
		[menu addItem:[NSMenuItem separatorItem]];
		for (NSString *path in paths) {
			NSString *standard = SPSSHKeyStandard(path);
			if ([listed containsObject:standard]) continue;
			[listed addObject:standard];
			BOOL found = [[NSFileManager defaultManager] fileExistsAtPath:standard];
			NSString *title = found ? standard.lastPathComponent : [NSString stringWithFormat:NSLocalizedString(@"%@ (missing)", @"ssh key menu: key file not found"), standard.lastPathComponent];
			add(title, SPSSHKeyMenuKeyFile).representedObject = standard;
		}
	};

	add(NSLocalizedString(@"Default Keys", @"ssh key menu: default keys"), SPSSHKeyMenuDefaultKeys).toolTip =
		NSLocalizedString(@"Tries the Default Keys (Settings ▸ SSH Keys) in order, then ssh's own keys and the ssh-agent.", @"ssh key menu: default keys tooltip");
	add(NSLocalizedString(@"No SSH key", @"ssh key menu: no key"), SPSSHKeyMenuNoKey).toolTip =
		NSLocalizedString(@"Uses no key at all: the SSH password only.", @"ssh key menu: no key tooltip");
	addKeys(defaultKeys);
	addKeys(otherKeys);
	if (selected.length && !noKey && ![listed containsObject:SPSSHKeyStandard(selected)]) {
		[menu addItem:[NSMenuItem separatorItem]];
		NSString *standard = SPSSHKeyStandard(selected);
		NSString *title = [NSString stringWithFormat:NSLocalizedString(@"%@ (not in SSH Keys)", @"ssh key menu: a key file outside the keys"), standard.lastPathComponent];
		add(title, SPSSHKeyMenuKeyFile).representedObject = standard;
		[listed addObject:standard];
	}
	[menu addItem:[NSMenuItem separatorItem]];
	add(NSLocalizedString(@"Manage SSH Keys…", @"ssh key menu: open settings ssh keys"), SPSSHKeyMenuManageKeys);
	return menu;
}

+ (NSMenuItem *)itemInMenu:(NSMenu *)menu forSelectedKeyPath:(NSString *)selected noKey:(BOOL)noKey
{
	NSString *standard = selected.length ? SPSSHKeyStandard(selected) : nil;
	for (NSMenuItem *item in menu.itemArray) {
		if (noKey) { if (item.tag == SPSSHKeyMenuNoKey) return item; continue; }
		if (standard && item.tag == SPSSHKeyMenuKeyFile && [item.representedObject isEqualToString:standard]) return item;
		if (!standard && item.tag == SPSSHKeyMenuDefaultKeys) return item;
	}
	return nil;
}

@end
