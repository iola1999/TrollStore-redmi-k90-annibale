#import <Foundation/Foundation.h>
#import <archive.h>
#import <archive_entry.h>
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

static NSString *const TrollStoreErrorDomain = @"TrollStoreErrorDomain";
static unsigned gOpenArchiveCount = 0;

static NSDictionary *
dumpEntitlementsFromBinaryData(NSData *binaryData)
{
	NSString *tag = [[NSString alloc] initWithData:binaryData encoding:NSUTF8StringEncoding];
	return tag ? @{ @"binary-tag" : tag } : @{};
}

@interface TSAppInfo : NSObject
{
	NSString *_path;
	BOOL _isArchive;
	struct archive *_archive;
	NSString *_cachedAppBundleName;
	NSDictionary *_cachedInfoDictionary;
	NSDictionary *_cachedInfoDictionariesByPluginSubpaths;
	NSDictionary *_cachedEntitlementsByBinarySubpaths;
	int64_t _cachedSize;
	BOOL _archiveIndexed;
	NSArray<NSString *> *_cachedArchiveEntryPaths;
	NSDictionary<NSString *, NSData *> *_cachedArchiveIconData;
}
- (instancetype)initWithIPAPath:(NSString *)ipaPath;
- (int)openArchive;
- (void)closeArchive;
- (void)enumerateArchive:(void (^)(struct archive_entry *entry, BOOL *stop))enumerateBlock;
- (struct archive_entry *)archiveEntryForSubpath:(NSString *)subpath;
- (NSError *)determineAppBundleName;
- (NSError *)loadInfoDictionary;
- (NSError *)loadEntitlements;
- (NSError *)loadSize;
- (NSData *)tsArchiveDataForSubpath:(NSString *)subpath;
@end

@implementation TSAppInfo

#import "TSAppInfoArchive.inc"

- (instancetype)initWithIPAPath:(NSString *)ipaPath
{
	self = [super init];
	if (self) {
		_path = ipaPath;
		_isArchive = YES;
	}
	return self;
}

- (void)dealloc
{
	[self closeArchive];
}

- (int)openArchive
{
	if (_archive) {
		[self closeArchive];
	}
	gOpenArchiveCount++;
	_archive = archive_read_new();
	archive_read_support_format_all(_archive);
	archive_read_support_filter_all(_archive);
	int r = archive_read_open_filename(_archive, _path.fileSystemRepresentation, 10240);
	return r ? r : 0;
}

- (void)closeArchive
{
	if (_archive) {
		archive_read_close(_archive);
		archive_read_free(_archive);
		_archive = nil;
	}
}

- (void)enumerateArchive:(void (^)(struct archive_entry *entry, BOOL *stop))enumerateBlock
{
	[self openArchive];
	struct archive_entry *entry;
	for (;;) {
		int r = archive_read_next_header(_archive, &entry);
		if (r == ARCHIVE_EOF) break;
		if (r < ARCHIVE_WARN) return;
		BOOL stop = NO;
		enumerateBlock(entry, &stop);
		if (stop) break;
	}
}

- (struct archive_entry *)archiveEntryForSubpath:(NSString *)subpath
{
	__block struct archive_entry *outEntry = nil;
	[self enumerateArchive:^(struct archive_entry *entry, BOOL *stop) {
		const char *raw = archive_entry_pathname(entry);
		if (!raw) return;
		NSString *currentSubpath = [NSString stringWithUTF8String:raw];
		if ([currentSubpath isEqualToString:subpath]) {
			outEntry = entry;
			*stop = YES;
		}
	}];
	return outEntry;
}

- (NSError *)determineAppBundleName
{
	if (!_cachedAppBundleName && _isArchive) {
		[self tsEnsureArchiveIndex];
		if (!_cachedAppBundleName) {
			return [NSError errorWithDomain:TrollStoreErrorDomain code:301 userInfo:nil];
		}
	}
	return nil;
}

- (NSError *)loadInfoDictionary
{
	if (_isArchive && _cachedAppBundleName) {
		[self tsEnsureArchiveIndex];
	}
	if (!_cachedInfoDictionary) {
		return [NSError errorWithDomain:TrollStoreErrorDomain code:302 userInfo:nil];
	}
	return nil;
}

- (NSError *)loadEntitlements
{
	if (!_cachedEntitlementsByBinarySubpaths) {
		NSMutableDictionary *ent = [NSMutableDictionary new];
		if (_isArchive) {
			[self tsEnsureArchiveIndex];
			NSError *err = [self tsLoadArchiveEntitlementsInto:ent];
			if (err) return err;
		}
		_cachedEntitlementsByBinarySubpaths = ent.copy;
	}
	return nil;
}

- (NSError *)loadSize
{
	if (_isArchive) {
		[self tsEnsureArchiveIndex];
	}
	return nil;
}

- (BOOL)archiveClosed { return _archive == nil; }
- (NSString *)bundleName { return _cachedAppBundleName; }
- (NSDictionary *)infoDict { return _cachedInfoDictionary; }
- (NSDictionary *)pluginDicts { return _cachedInfoDictionariesByPluginSubpaths; }
- (NSDictionary *)entitlements { return _cachedEntitlementsByBinarySubpaths; }
- (int64_t)cachedSize { return _cachedSize; }
- (NSArray<NSString *> *)entryPaths { return _cachedArchiveEntryPaths; }
- (NSDictionary<NSString *, NSData *> *)cachedIconData { return _cachedArchiveIconData; }

@end

static NSString *
makeZipFromEntries(NSString *dir, NSString *zipName, NSArray<NSArray *> *orderedEntries)
{
	NSFileManager *fm = [NSFileManager defaultManager];
	NSString *stage = [dir stringByAppendingPathComponent:[zipName stringByDeletingPathExtension]];
	assert([fm createDirectoryAtPath:stage withIntermediateDirectories:YES attributes:nil error:nil]);
	NSString *zipPath = [dir stringByAppendingPathComponent:zipName];

	NSMutableArray<NSString *> *args = [NSMutableArray arrayWithObjects:@"-q", zipPath, nil];
	for (NSArray *pair in orderedEntries) {
		NSString *rel = pair[0];
		NSData *data = pair[1];
		NSString *full = [stage stringByAppendingPathComponent:rel];
		assert([fm createDirectoryAtPath:full.stringByDeletingLastPathComponent
		     withIntermediateDirectories:YES attributes:nil error:nil]);
		assert([data writeToFile:full atomically:YES]);
		[args addObject:rel];
	}

	NSTask *task = [[NSTask alloc] init];
	task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/zip"];
	task.currentDirectoryURL = [NSURL fileURLWithPath:stage];
	task.arguments = args;
	assert([task launchAndReturnError:nil]);
	[task waitUntilExit];
	assert(task.terminationStatus == 0);
	return zipPath;
}

static NSData *
plistBytes(NSDictionary *dict)
{
	NSError *err = nil;
	NSData *d = [NSPropertyListSerialization dataWithPropertyList:dict
	                                                       format:NSPropertyListBinaryFormat_v1_0
	                                                      options:0
	                                                        error:&err];
	assert(d != nil && err == nil);
	return d;
}

int
main(void)
{
	@autoreleasepool {
		NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:
		                 [NSString stringWithFormat:@"ts-appinfo-%u", arc4random()]];
		assert([[NSFileManager defaultManager] createDirectoryAtPath:tmp
		                                 withIntermediateDirectories:YES
		                                                  attributes:nil
		                                                       error:nil]);

		/* 1. Standard IPA with reversed order (PlugIns + icons before Info.plist) + 200 filler files. */
		NSData *icon60 = [@"PNG-ICON-60x60@2x" dataUsingEncoding:NSUTF8StringEncoding];
		NSData *icon76 = [@"PNG-ICON-76x76@2x" dataUsingEncoding:NSUTF8StringEncoding];
		NSData *mainBin = [@"MAIN-EXEC-DATA" dataUsingEncoding:NSUTF8StringEncoding];
		NSData *plugABin = [@"PLUGA-EXEC-DATA" dataUsingEncoding:NSUTF8StringEncoding];
		NSData *plugBBin = [@"PLUGB-EXEC-DATA" dataUsingEncoding:NSUTF8StringEncoding];
		NSData *mainPlist = plistBytes(@{
			@"CFBundleIdentifier" : @"com.example.demo",
			@"CFBundleExecutable" : @"DemoApp",
			@"CFBundleIcons" : @{ @"CFBundlePrimaryIcon" : @{ @"CFBundleIconName" : @"AppIcon" } },
		});
		NSData *plugAInfo = plistBytes(@{ @"CFBundleIdentifier" : @"com.example.demo.a", @"CFBundleExecutable" : @"PlugA" });
		NSData *plugBInfo = plistBytes(@{ @"CFBundleIdentifier" : @"com.example.demo.b", @"CFBundleExecutable" : @"PlugB" });

		NSMutableArray<NSArray *> *entries = [NSMutableArray arrayWithArray:@[
			@[ @"Payload/Demo.app/PlugIns/A.appex/Info.plist", plugAInfo ],
			@[ @"Payload/Demo.app/AppIcon60x60@2x.png", icon60 ],
			@[ @"Payload/Demo.app/PlugIns/B.appex/PlugB", plugBBin ],
			@[ @"Payload/Demo.app/AppIcon76x76@2x.png", icon76 ],
			@[ @"Payload/Demo.app/PlugIns/B.appex/Info.plist", plugBInfo ],
			@[ @"Payload/Demo.app/DemoApp", mainBin ],
			@[ @"Payload/Demo.app/PlugIns/A.appex/PlugA", plugABin ],
			@[ @"Payload/Demo.app/Info.plist", mainPlist ],
		]];
		NSData *filler = [@"0123456789abcdef" dataUsingEncoding:NSUTF8StringEncoding];
		int64_t expectedSize = 0;
		for (NSArray *pair in entries) expectedSize += ((NSData *)pair[1]).length;
		for (int i = 0; i < 200; i++) {
			[entries addObject:@[ [NSString stringWithFormat:@"Payload/Demo.app/Assets/blob_%03d.dat", i], filler ]];
			expectedSize += filler.length;
		}
		NSString *ipa1 = makeZipFromEntries(tmp, @"demo.ipa", entries);

		gOpenArchiveCount = 0;
		TSAppInfo *info = [[TSAppInfo alloc] initWithIPAPath:ipa1];
		assert([info determineAppBundleName] == nil);
		assert([info loadInfoDictionary] == nil);
		assert([info loadSize] == nil);
		assert([info archiveClosed]);
		assert(gOpenArchiveCount == 1);
		assert([[info bundleName] isEqualToString:@"Demo.app"]);
		assert([[info infoDict][@"CFBundleIdentifier"] isEqualToString:@"com.example.demo"]);
		assert([info pluginDicts].count == 2);
		assert([info cachedSize] == expectedSize);
		assert([info entryPaths].count == 4); /* Info.plist, DemoApp, 2 icons */

		/* Cached icon reads must incur 0 additional archive opens. */
		assert([[info tsArchiveDataForSubpath:@"Payload/Demo.app/AppIcon60x60@2x.png"] isEqualToData:icon60]);
		assert([[info tsArchiveDataForSubpath:@"Payload/Demo.app/AppIcon76x76@2x.png"] isEqualToData:icon76]);
		assert(gOpenArchiveCount == 1);

		/* Batched entitlements read (main + 2 plugins) must open archive exactly once more (total = 2). */
		assert([info loadEntitlements] == nil);
		assert([info archiveClosed]);
		assert(gOpenArchiveCount == 2);
		NSDictionary *ents = [info entitlements];
		assert(ents.count == 3);
		assert([ents[@"Payload/Demo.app/DemoApp"][@"binary-tag"] isEqualToString:@"MAIN-EXEC-DATA"]);
		assert([ents[@"Payload/Demo.app/PlugIns/A.appex/PlugA"][@"binary-tag"] isEqualToString:@"PLUGA-EXEC-DATA"]);
		assert([ents[@"Payload/Demo.app/PlugIns/B.appex/PlugB"][@"binary-tag"] isEqualToString:@"PLUGB-EXEC-DATA"]);

		/* 2. Oversized (> 1 MiB) icon falls back cleanly without breaking indexing. */
		NSMutableData *bigIcon = [NSMutableData dataWithLength:(1024 * 1024 + 64)];
		((uint8_t *)bigIcon.mutableBytes)[0] = 0x89;
		((uint8_t *)bigIcon.mutableBytes)[bigIcon.length - 1] = 0x5A;
		NSString *ipaBig = makeZipFromEntries(tmp, @"bigicon.ipa", @[
			@[ @"Payload/Big.app/Info.plist", mainPlist ],
			@[ @"Payload/Big.app/DemoApp", mainBin ],
			@[ @"Payload/Big.app/AppIconBig.png", bigIcon ],
		]);
		gOpenArchiveCount = 0;
		TSAppInfo *bigInfo = [[TSAppInfo alloc] initWithIPAPath:ipaBig];
		assert([bigInfo determineAppBundleName] == nil);
		assert(gOpenArchiveCount == 1);
		NSData *gotBig = [bigInfo tsArchiveDataForSubpath:@"Payload/Big.app/AppIconBig.png"];
		assert([gotBig isEqualToData:bigIcon]);
		assert([bigInfo archiveClosed]);
		assert(gOpenArchiveCount == 2);

		// 3. Missing Payload/*.app -> error 301.
		NSString *ipaNoApp = makeZipFromEntries(tmp, @"noapp.ipa", @[
			@[ @"README.txt", filler ],
		]);
		TSAppInfo *noApp = [[TSAppInfo alloc] initWithIPAPath:ipaNoApp];
		NSError *err301 = [noApp determineAppBundleName];
		assert(err301 != nil && err301.code == 301 && [noApp archiveClosed]);

		/* 4. Missing Info.plist -> error 302. */
		NSString *ipaNoPlist = makeZipFromEntries(tmp, @"noplist.ipa", @[
			@[ @"Payload/Empty.app/DemoApp", mainBin ],
		]);
		TSAppInfo *noPlist = [[TSAppInfo alloc] initWithIPAPath:ipaNoPlist];
		assert([noPlist determineAppBundleName] == nil);
		NSError *err302 = [noPlist loadInfoDictionary];
		assert(err302 != nil && err302.code == 302 && [noPlist archiveClosed]);

		/* 5. Missing main binary -> error 303. */
		NSString *ipaNoBin = makeZipFromEntries(tmp, @"nobin.ipa", @[
			@[ @"Payload/NoBin.app/Info.plist", mainPlist ],
		]);
		TSAppInfo *noBin = [[TSAppInfo alloc] initWithIPAPath:ipaNoBin];
		assert([noBin determineAppBundleName] == nil);
		assert([noBin loadInfoDictionary] == nil);
		NSError *err303 = [noBin loadEntitlements];
		assert(err303 != nil && err303.code == 303 && [noBin archiveClosed]);

		/* 6. Unrelated root PNGs before and after Info.plist are pruned/skipped while AppIcon stays cached. */
		NSData *spriteData = [@"UNRELATED-SPRITE-PNG" dataUsingEncoding:NSUTF8StringEncoding];
		NSString *ipaSprites = makeZipFromEntries(tmp, @"sprites.ipa", @[
			@[ @"Payload/Sprites.app/sprite_before.png", spriteData ],
			@[ @"Payload/Sprites.app/AppIcon60x60@2x.png", icon60 ],
			@[ @"Payload/Sprites.app/Info.plist", mainPlist ],
			@[ @"Payload/Sprites.app/sprite_after.png", spriteData ],
			@[ @"Payload/Sprites.app/DemoApp", mainBin ],
		]);
		gOpenArchiveCount = 0;
		TSAppInfo *spriteInfo = [[TSAppInfo alloc] initWithIPAPath:ipaSprites];
		assert([spriteInfo determineAppBundleName] == nil);
		assert(gOpenArchiveCount == 1);
		assert([spriteInfo cachedIconData].count == 1);
		assert([spriteInfo cachedIconData][@"Payload/Sprites.app/AppIcon60x60@2x.png"] != nil);
		assert([spriteInfo cachedIconData][@"Payload/Sprites.app/sprite_before.png"] == nil);
		assert([spriteInfo cachedIconData][@"Payload/Sprites.app/sprite_after.png"] == nil);
		assert([[spriteInfo tsArchiveDataForSubpath:@"Payload/Sprites.app/AppIcon60x60@2x.png"] isEqualToData:icon60]);
		assert(gOpenArchiveCount == 1);

		[[NSFileManager defaultManager] removeItemAtPath:tmp error:nil];
		puts("PASS: TSAppInfo single-pass archive index + batched entitlements (2 opens, 6/6 scenarios)");
	}
	return 0;
}
