/* Single-pass IPA archive indexing and batched entitlement extraction for TSAppInfo.
 * Included directly inside @implementation TSAppInfo (TSAppInfo.m). */

static const int64_t kTSArchiveMaxInlineIconBytes = 1024 * 1024;
static const int64_t kTSArchiveMaxTotalIconCacheBytes = 8 * 1024 * 1024;
static const int64_t kTSArchiveMaxPlistBytes = 16 * 1024 * 1024;

static NSString *
tsPrimaryIconNameFromInfoDictionary(NSDictionary *infoDict)
{
	if (![infoDict isKindOfClass:NSDictionary.class]) {
		return nil;
	}
	NSDictionary *cfBundleIcons = infoDict[@"CFBundleIcons"];
	if (!cfBundleIcons) {
		cfBundleIcons = infoDict[@"CFBundleIcons~ipad"];
	}
	if (![cfBundleIcons isKindOfClass:NSDictionary.class]) {
		return nil;
	}
	NSDictionary *cfBundlePrimaryIcon = cfBundleIcons[@"CFBundlePrimaryIcon"];
	if (![cfBundlePrimaryIcon isKindOfClass:NSDictionary.class]) {
		return nil;
	}
	NSString *potentialIconName = cfBundlePrimaryIcon[@"CFBundleIconName"];
	if ([potentialIconName isKindOfClass:NSString.class]) {
		return potentialIconName;
	}
	NSArray *cfBundleIconFiles = cfBundlePrimaryIcon[@"CFBundleIconFiles"];
	if ([cfBundleIconFiles isKindOfClass:NSArray.class]) {
		NSString *oneIconFile = cfBundleIconFiles.firstObject;
		NSString *otherIconFile = cfBundleIconFiles.lastObject;
		if ([oneIconFile isKindOfClass:NSString.class] &&
		    [otherIconFile isKindOfClass:NSString.class]) {
			return [oneIconFile commonPrefixWithString:otherIconFile options:NSLiteralSearch];
		}
	}
	return nil;
}

static BOOL
tsArchivePathIsIconCandidate(NSArray<NSString *> *components)
{
	if (components.count != 3) {
		return NO;
	}
	NSString *ext = components[2].pathExtension.lowercaseString;
	return [ext isEqualToString:@"png"] ||
	       [ext isEqualToString:@"jpg"] ||
	       [ext isEqualToString:@"jpeg"];
}

static BOOL
tsArchiveShouldInlineIcon(NSArray<NSString *> *components, BOOL hasMainInfoDict, NSString *knownIconPrefix)
{
	if (components.count != 3 || [components[2] isEqualToString:@"/"]) {
		return NO;
	}
	if (hasMainInfoDict) {
		if (!knownIconPrefix) {
			return NO;
		}
		if (knownIconPrefix.length > 0) {
			return [components[2] hasPrefix:knownIconPrefix];
		}
	}
	return tsArchivePathIsIconCandidate(components);
}

- (NSData *)tsReadCurrentArchiveEntryDataWithEntry:(struct archive_entry *)entry maxBytes:(int64_t)maxBytes
{
	if (!_archive || !entry) {
		return nil;
	}
	int64_t size = archive_entry_size(entry);
	if (size <= 0 || (maxBytes > 0 && size > maxBytes)) {
		return nil;
	}
	void *buf = malloc((size_t)size);
	if (!buf) {
		return nil;
	}
	la_ssize_t total = 0;
	while (total < size) {
		la_ssize_t n = archive_read_data(_archive, (uint8_t *)buf + total, (size_t)(size - total));
		if (n <= 0) {
			free(buf);
			return nil;
		}
		total += n;
	}
	return [NSData dataWithBytesNoCopy:buf length:(NSUInteger)size freeWhenDone:YES];
}

- (void)tsEnsureArchiveIndex
{
	if (!_isArchive || _archiveIndexed) {
		return;
	}

	NSMutableDictionary<NSString *, NSDictionary *> *pluginInfoDictionaries = [NSMutableDictionary new];
	NSMutableArray<NSString *> *entryPaths = [NSMutableArray new];
	NSMutableDictionary<NSString *, NSData *> *iconDataBySubpath = [NSMutableDictionary new];
	__block int64_t totalSize = 0;
	__block int64_t cachedIconBytes = 0;
	__block NSString *bundleName = _cachedAppBundleName;
	__block NSDictionary *mainInfoDict = _cachedInfoDictionary;
	__block NSString *knownIconPrefix = mainInfoDict ? tsPrimaryIconNameFromInfoDictionary(mainInfoDict) : nil;

	[self enumerateArchive:^(struct archive_entry *entry, BOOL *stop) {
		(void)stop;
		int64_t entrySize = archive_entry_size(entry);
		if (entrySize > 0) {
			totalSize += entrySize;
		}

		const char *rawPath = archive_entry_pathname(entry);
		if (!rawPath) {
			return;
		}
		NSString *currentSubpath = [NSString stringWithUTF8String:rawPath];
		if (!currentSubpath.length) {
			return;
		}
		NSArray<NSString *> *comps = currentSubpath.pathComponents;
		if (comps.count < 3 || ![comps[0] isEqualToString:@"Payload"] ||
		    ![comps[1].pathExtension isEqualToString:@"app"]) {
			return;
		}
		if (!bundleName) {
			bundleName = comps[1];
		}
		if (![comps[1] isEqualToString:bundleName]) {
			return;
		}

		if (comps.count == 3) {
			if ([comps[2] isEqualToString:@"/"]) {
				return;
			}
			[entryPaths addObject:currentSubpath];
			if (!mainInfoDict && [comps[2] isEqualToString:@"Info.plist"]) {
				NSData *plistData = [self tsReadCurrentArchiveEntryDataWithEntry:entry
				                                                        maxBytes:kTSArchiveMaxPlistBytes];
				if (plistData) {
					id parsed = [NSPropertyListSerialization propertyListWithData:plistData
					                                                      options:NSPropertyListImmutable
					                                                       format:nil
					                                                        error:nil];
					if ([parsed isKindOfClass:NSDictionary.class]) {
						mainInfoDict = parsed;
						knownIconPrefix = tsPrimaryIconNameFromInfoDictionary(mainInfoDict);
						if (!knownIconPrefix) {
							[iconDataBySubpath removeAllObjects];
							cachedIconBytes = 0;
						} else if (knownIconPrefix.length > 0 && iconDataBySubpath.count > 0) {
							NSMutableArray<NSString *> *drop = [NSMutableArray new];
							for (NSString *subpath in iconDataBySubpath) {
								if (![subpath.lastPathComponent hasPrefix:knownIconPrefix]) {
									[drop addObject:subpath];
								}
							}
							for (NSString *subpath in drop) {
								cachedIconBytes -= (int64_t)iconDataBySubpath[subpath].length;
								[iconDataBySubpath removeObjectForKey:subpath];
							}
						}
					}
				}
			} else if (tsArchiveShouldInlineIcon(comps, mainInfoDict != nil, knownIconPrefix) &&
			           entrySize > 0 &&
			           entrySize <= kTSArchiveMaxInlineIconBytes &&
			           cachedIconBytes + entrySize <= kTSArchiveMaxTotalIconCacheBytes) {
				NSData *iconData = [self tsReadCurrentArchiveEntryDataWithEntry:entry
				                                                       maxBytes:kTSArchiveMaxInlineIconBytes];
				if (iconData) {
					iconDataBySubpath[currentSubpath] = iconData;
					cachedIconBytes += (int64_t)iconData.length;
				}
			}
		} else if (comps.count == 5 &&
		           [comps[2] isEqualToString:@"PlugIns"] &&
		           [comps[4] isEqualToString:@"Info.plist"]) {
			NSData *plistData = [self tsReadCurrentArchiveEntryDataWithEntry:entry
			                                                        maxBytes:kTSArchiveMaxPlistBytes];
			if (plistData) {
				id parsed = [NSPropertyListSerialization propertyListWithData:plistData
				                                                      options:NSPropertyListImmutable
				                                                       format:nil
				                                                        error:nil];
				if ([parsed isKindOfClass:NSDictionary.class]) {
					pluginInfoDictionaries[currentSubpath.stringByDeletingLastPathComponent] = parsed;
				}
			}
		}
	}];
	[self closeArchive];

	_cachedSize = totalSize;
	_cachedAppBundleName = bundleName;
	_cachedInfoDictionary = mainInfoDict;
	_cachedInfoDictionariesByPluginSubpaths = pluginInfoDictionaries.copy;
	_cachedArchiveEntryPaths = entryPaths.copy;
	_cachedArchiveIconData = iconDataBySubpath.copy;
	_archiveIndexed = YES;
}

- (NSError *)tsLoadArchiveEntitlementsInto:(NSMutableDictionary *)entitlementsByBinarySubpaths
{
	NSMutableSet<NSString *> *remaining = [NSMutableSet new];
	NSString *mainBinarySubpath = nil;

	if (_cachedInfoDictionary && _cachedAppBundleName) {
		NSString *bundleExecutable = _cachedInfoDictionary[@"CFBundleExecutable"];
		if ([bundleExecutable isKindOfClass:NSString.class] && bundleExecutable.length) {
			mainBinarySubpath = [NSString stringWithFormat:@"Payload/%@/%@", _cachedAppBundleName, bundleExecutable];
			[remaining addObject:mainBinarySubpath];
		}
	}

	[_cachedInfoDictionariesByPluginSubpaths enumerateKeysAndObjectsUsingBlock:^(NSString *pluginSubpath, NSDictionary *infoDictionary, BOOL *stop) {
		(void)stop;
		NSString *pluginExecutable = infoDictionary[@"CFBundleExecutable"];
		if ([pluginExecutable isKindOfClass:NSString.class] && pluginExecutable.length) {
			[remaining addObject:[NSString stringWithFormat:@"%@/%@", pluginSubpath, pluginExecutable]];
		}
	}];

	__block BOOL foundMainBinary = NO;
	if (remaining.count > 0) {
		[self enumerateArchive:^(struct archive_entry *entry, BOOL *stop) {
			const char *rawPath = archive_entry_pathname(entry);
			if (!rawPath) {
				return;
			}
			NSString *currentSubpath = [NSString stringWithUTF8String:rawPath];
			if (!currentSubpath || ![remaining containsObject:currentSubpath]) {
				return;
			}
			if (mainBinarySubpath && [currentSubpath isEqualToString:mainBinarySubpath]) {
				foundMainBinary = YES;
			}
			NSData *binaryData = [self tsReadCurrentArchiveEntryDataWithEntry:entry maxBytes:0];
			if (binaryData) {
				NSDictionary *entitlements = dumpEntitlementsFromBinaryData(binaryData);
				if (entitlements) {
					entitlementsByBinarySubpaths[currentSubpath] = entitlements;
				}
			}
			[remaining removeObject:currentSubpath];
			if (remaining.count == 0) {
				*stop = YES;
			}
		}];
		[self closeArchive];
	}

	if (_cachedInfoDictionary && (!mainBinarySubpath || !foundMainBinary)) {
		NSString *errorDescription = @"Unable to locate main binary inside app bundle.";
		return [NSError errorWithDomain:TrollStoreErrorDomain code:303 userInfo:@{NSLocalizedDescriptionKey : errorDescription}];
	}
	return nil;
}

- (NSData *)tsArchiveDataForSubpath:(NSString *)subpath
{
	if (!subpath.length) {
		return nil;
	}
	[self tsEnsureArchiveIndex];
	NSData *cached = _cachedArchiveIconData[subpath];
	if (cached) {
		return cached;
	}
	struct archive_entry *entry = [self archiveEntryForSubpath:subpath];
	NSData *data = entry ? [self tsReadCurrentArchiveEntryDataWithEntry:entry maxBytes:0] : nil;
	[self closeArchive];
	return data;
}
