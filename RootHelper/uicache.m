#import <Foundation/Foundation.h>
#import <CoreServices/CoreServices.h>
#import "CoreServices.h"
#import <objc/runtime.h>
#import "dlfcn.h"
#import <TSUtil.h>
#import <version.h>
#import "sign.h"
#include <CommonCrypto/CommonDigest.h>
#include <fcntl.h>
#include <notify.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

// uicache on steroids

extern NSSet<NSString*>* immutableAppBundleIdentifiers(void);
extern NSDictionary* dumpEntitlementsFromBinaryAtPath(NSString* binaryPath);

NSDictionary *constructGroupsContainersForEntitlements(NSDictionary *entitlements, BOOL systemGroups) {
	if (!entitlements) return nil;

	NSString *entitlementForGroups;
	Class mcmClass;
	if (systemGroups) {
		entitlementForGroups = @"com.apple.security.system-groups";
		mcmClass = [MCMSystemDataContainer class];
	}
	else {
		entitlementForGroups = @"com.apple.security.application-groups";
		mcmClass = [MCMSharedDataContainer class];
	}

	NSArray *groupIDs = entitlements[entitlementForGroups];
	if (groupIDs && [groupIDs isKindOfClass:[NSArray class]]) {
		NSMutableDictionary *groupContainers = [NSMutableDictionary new];

		for (NSString *groupID in groupIDs) {
			MCMContainer *container = [mcmClass containerWithIdentifier:groupID createIfNecessary:YES existed:nil error:nil];
			if (container.url) {
				groupContainers[groupID] = container.url.path;
			}
		}

		return groupContainers.copy;
	}

	return nil;
}

BOOL constructContainerizationForEntitlements(NSDictionary *entitlements, NSString **customContainerOut) {
	NSNumber *noContainer = entitlements[@"com.apple.private.security.no-container"];
	if (noContainer && [noContainer isKindOfClass:[NSNumber class]]) {
		if (noContainer.boolValue) {
			return NO;
		}
	}

	NSObject *containerRequired = entitlements[@"com.apple.private.security.container-required"];
	if (containerRequired && [containerRequired isKindOfClass:[NSNumber class]]) {
		if (!((NSNumber *)containerRequired).boolValue) {
			return NO;
		}
	}
	else if (containerRequired && [containerRequired isKindOfClass:[NSString class]]) {
		*customContainerOut = (NSString *)containerRequired;
	}

	return YES;
}

NSString *constructTeamIdentifierForEntitlements(NSDictionary *entitlements) {
	NSString *teamIdentifier = entitlements[@"com.apple.developer.team-identifier"];
	if (teamIdentifier && [teamIdentifier isKindOfClass:[NSString class]]) {
		return teamIdentifier;
	}
	return nil;
}

NSDictionary *constructEnvironmentVariablesForContainerPath(NSString *containerPath, BOOL isContainerized) {
	NSString *homeDir = isContainerized ? containerPath : @"/var/mobile";
	NSString *tmpDir = isContainerized ? [containerPath stringByAppendingPathComponent:@"tmp"] : @"/var/tmp";
	return @{
		@"CFFIXED_USER_HOME" : homeDir,
		@"HOME" : homeDir,
		@"TMPDIR" : tmpDir
	};
}

bool registerPath(NSString *path, BOOL unregister, BOOL forceSystem) {
	if (!path) return false;

	LSApplicationWorkspace *workspace = [LSApplicationWorkspace defaultWorkspace];
	if (unregister && ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
		LSApplicationProxy *app = [LSApplicationProxy applicationProxyForIdentifier:path];
		if (app.bundleURL) {
			path = [app bundleURL].path;
		}
	}

	path = path.stringByResolvingSymlinksInPath.stringByStandardizingPath;

	NSDictionary *appInfoPlist = [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"Info.plist"]];
	NSString *appBundleID = [appInfoPlist objectForKey:@"CFBundleIdentifier"];

	if([immutableAppBundleIdentifiers() containsObject:appBundleID.lowercaseString]) {
		LSApplicationProxy *existing = [LSApplicationProxy applicationProxyForIdentifier:appBundleID];
		NSLog(@"Error: refusing to %s immutable app %@ (registered=%@, target=%@)",
		      unregister ? "unregister" : "register", appBundleID, existing.bundleURL.path, path);
		return false;
	}

	if (appBundleID && !unregister) {
		NSString *appExecutablePath = [path stringByAppendingPathComponent:appInfoPlist[@"CFBundleExecutable"]];
		NSDictionary *entitlements = dumpEntitlementsFromBinaryAtPath(appExecutablePath);

		NSString *appDataContainerID = appBundleID;
		BOOL appContainerized = constructContainerizationForEntitlements(entitlements, &appDataContainerID);

		MCMContainer *appDataContainer = [NSClassFromString(@"MCMAppDataContainer") containerWithIdentifier:appDataContainerID createIfNecessary:YES existed:nil error:nil];
		NSString *containerPath = [appDataContainer url].path;
		if (appContainerized && containerPath.length == 0) {
			NSLog(@"Error: Unable to resolve data container for containerized app %@ (%@)", appBundleID, appDataContainerID);
			return false;
		}

		BOOL isRemovableSystemApp = [[NSFileManager defaultManager] fileExistsAtPath:[@"/System/Library/AppSignatures" stringByAppendingPathComponent:appBundleID]];
		BOOL registerAsUser = tsIsContainerPath(path) && !isRemovableSystemApp && !forceSystem;

		NSMutableDictionary *dictToRegister = [NSMutableDictionary dictionary];

		// Add entitlements

		if (entitlements) {
			dictToRegister[@"Entitlements"] = entitlements;
		}

		// Misc
	
		dictToRegister[@"ApplicationType"] = registerAsUser ? @"User" : @"System";
		dictToRegister[@"CFBundleIdentifier"] = appBundleID;
		dictToRegister[@"CodeInfoIdentifier"] = appBundleID;
		dictToRegister[@"CompatibilityState"] = @0;
		dictToRegister[@"IsContainerized"] = @(appContainerized);
		if (containerPath) {
			dictToRegister[@"Container"] = containerPath;
			dictToRegister[@"EnvironmentVariables"] = constructEnvironmentVariablesForContainerPath(containerPath, appContainerized);
		}
		dictToRegister[@"IsDeletable"] = @(![appBundleID isEqualToString:APP_ID] && kCFCoreFoundationVersionNumber >= kCFCoreFoundationVersionNumber_iOS_15_0);
		dictToRegister[@"Path"] = path;
		for (NSString *key in @[@"CFBundleName", @"CFBundleDisplayName", @"CFBundlePackageType",
		                        @"CFBundleShortVersionString", @"CFBundleVersion",
		                        @"CFBundleIcons", @"CFBundleIcons~ipad", @"CFBundleIconFiles", @"CFBundleIconFile"]) {
			if (appInfoPlist[key]) {
				dictToRegister[key] = appInfoPlist[key];
			}
		}
		
		dictToRegister[@"SignerOrganization"] = @"Apple Inc.";
		dictToRegister[@"SignatureVersion"] = @132352;
		dictToRegister[@"SignerIdentity"] = @"Apple iPhone OS Application Signing";
		dictToRegister[@"IsAdHocSigned"] = @YES;
		dictToRegister[@"LSInstallType"] = @1;
		dictToRegister[@"HasMIDBasedSINF"] = @0;
		dictToRegister[@"MissingSINF"] = @0;
		dictToRegister[@"FamilyID"] = @0;
		dictToRegister[@"IsOnDemandInstallCapable"] = @0;

		NSString *teamIdentifier = constructTeamIdentifierForEntitlements(entitlements);
		if (teamIdentifier) dictToRegister[@"TeamIdentifier"] = teamIdentifier;

		// Add group containers

		NSDictionary *appGroupContainers = constructGroupsContainersForEntitlements(entitlements, NO);
		NSDictionary *systemGroupContainers = constructGroupsContainersForEntitlements(entitlements, YES);
		NSMutableDictionary *groupContainers = [NSMutableDictionary new];
		[groupContainers addEntriesFromDictionary:appGroupContainers];
		[groupContainers addEntriesFromDictionary:systemGroupContainers];
		if (groupContainers.count) {
			if (appGroupContainers.count) {
				dictToRegister[@"HasAppGroupContainers"] = @YES;
			}
			if (systemGroupContainers.count) {
				dictToRegister[@"HasSystemGroupContainers"] = @YES;
			}
			dictToRegister[@"GroupContainers"] = groupContainers.copy;
		}

		// Add plugins

		NSString *pluginsPath = [path stringByAppendingPathComponent:@"PlugIns"];
		NSArray *plugins = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:pluginsPath error:nil];

		NSMutableDictionary *bundlePlugins = [NSMutableDictionary dictionary];
		for (NSString *pluginName in plugins) {
			NSString *pluginPath = [pluginsPath stringByAppendingPathComponent:pluginName];

			NSDictionary *pluginInfoPlist = [NSDictionary dictionaryWithContentsOfFile:[pluginPath stringByAppendingPathComponent:@"Info.plist"]];
			NSString *pluginBundleID = [pluginInfoPlist objectForKey:@"CFBundleIdentifier"];

			if (!pluginBundleID) continue;
			NSString *pluginExecutablePath = [pluginPath stringByAppendingPathComponent:pluginInfoPlist[@"CFBundleExecutable"]];
			NSDictionary *pluginEntitlements = dumpEntitlementsFromBinaryAtPath(pluginExecutablePath);
			NSString *pluginDataContainerID = pluginBundleID;
			BOOL pluginContainerized = constructContainerizationForEntitlements(pluginEntitlements, &pluginDataContainerID);

			MCMContainer *pluginContainer = [NSClassFromString(@"MCMPluginKitPluginDataContainer") containerWithIdentifier:pluginDataContainerID createIfNecessary:YES existed:nil error:nil];
			NSString *pluginContainerPath = [pluginContainer url].path;

			NSMutableDictionary *pluginDict = [NSMutableDictionary dictionary];

			// Add entitlements
			if (pluginEntitlements) {
				pluginDict[@"Entitlements"] = pluginEntitlements;
			}

			// Misc

			pluginDict[@"ApplicationType"] = @"PluginKitPlugin";
			pluginDict[@"CFBundleIdentifier"] = pluginBundleID;
			pluginDict[@"CodeInfoIdentifier"] = pluginBundleID;
			pluginDict[@"CompatibilityState"] = @0;
			
			pluginDict[@"IsContainerized"] = @(pluginContainerized);
			if (pluginContainerPath) {
				pluginDict[@"Container"] = pluginContainerPath;
				pluginDict[@"EnvironmentVariables"] = constructEnvironmentVariablesForContainerPath(pluginContainerPath, pluginContainerized);
			}
			pluginDict[@"Path"] = pluginPath;
			pluginDict[@"PluginOwnerBundleID"] = appBundleID;
			pluginDict[@"SignerOrganization"] = @"Apple Inc.";
			pluginDict[@"SignatureVersion"] = @132352;
			pluginDict[@"SignerIdentity"] = @"Apple iPhone OS Application Signing";

			NSString *pluginTeamIdentifier = constructTeamIdentifierForEntitlements(pluginEntitlements);
			if (pluginTeamIdentifier) pluginDict[@"TeamIdentifier"] = pluginTeamIdentifier;

			// Add plugin group containers

			NSDictionary *pluginAppGroupContainers = constructGroupsContainersForEntitlements(pluginEntitlements, NO);
			NSDictionary *pluginSystemGroupContainers = constructGroupsContainersForEntitlements(pluginEntitlements, YES);
			NSMutableDictionary *pluginGroupContainers = [NSMutableDictionary new];
			[pluginGroupContainers addEntriesFromDictionary:pluginAppGroupContainers];
			[pluginGroupContainers addEntriesFromDictionary:pluginSystemGroupContainers];
			if (pluginGroupContainers.count) {
				if (pluginAppGroupContainers.count) {
					pluginDict[@"HasAppGroupContainers"] = @YES;
				}
				if (pluginSystemGroupContainers.count) {
					pluginDict[@"HasSystemGroupContainers"] = @YES;
				}
				pluginDict[@"GroupContainers"] = pluginGroupContainers.copy;
			}

			[bundlePlugins setObject:pluginDict forKey:pluginBundleID];
		}
		[dictToRegister setObject:bundlePlugins forKey:@"_LSBundlePlugins"];

		if (![workspace registerApplicationDictionary:dictToRegister]) {
			NSLog(@"Error: Unable to register %@", path);
			NSLog(@"Used dictionary: {");
			[dictToRegister enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSObject *obj, BOOL *stop) {
				NSLog(@"%@ = %@", key, obj);
			}];
			NSLog(@"}");
			return false;
		}
	} else {
		NSURL *url = [NSURL fileURLWithPath:path];
		if (![workspace unregisterApplication:url]) {
			NSLog(@"Error: Unable to unregister %@", path);
			return false;
		}
	}
	notify_post("com.apple.LaunchServices.ApplicationsChanged");
	notify_post("com.apple.LaunchServices.applicationRegistered");
	notify_post("com.annibale.var_save");
	sync();
	return true;
}

void fixPermissionsOfAppBundle(NSString *appBundlePath)
{
	NSFileManager *fm = [NSFileManager defaultManager];
	chown(appBundlePath.fileSystemRepresentation, 33, 33);
	chmod(appBundlePath.fileSystemRepresentation, 0755);

	NSURL *fileURL;
	NSDirectoryEnumerator *enumerator = [fm enumeratorAtURL:[NSURL fileURLWithPath:appBundlePath] includingPropertiesForKeys:nil options:0 errorHandler:nil];
	while ((fileURL = [enumerator nextObject])) {
		NSString *filePath = fileURL.path;
		BOOL isDir = NO;
		[fm fileExistsAtPath:filePath isDirectory:&isDir];
		chown(filePath.fileSystemRepresentation, 33, 33);
		chmod(filePath.fileSystemRepresentation, (isDir || isMachoFile(filePath)) ? 0755 : 0644);
	}

	NSString *helperPath = [appBundlePath stringByAppendingPathComponent:@"trollstorehelper"];
	if ([fm fileExistsAtPath:helperPath]) {
		chown(helperPath.fileSystemRepresentation, 0, 0);
		chmod(helperPath.fileSystemRepresentation, 0755);
	}
}

static NSString *sha256HexOfFiles(NSArray<NSString *> *paths)
{
	CC_SHA256_CTX ctx;
	CC_SHA256_Init(&ctx);
	for (NSString *path in paths) {
		NSData *data = [NSData dataWithContentsOfFile:path];
		if (data.length > 0) {
			CC_SHA256_Update(&ctx, data.bytes, (CC_LONG)data.length);
		}
	}
	uint8_t digest[CC_SHA256_DIGEST_LENGTH];
	CC_SHA256_Final(digest, &ctx);
	NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
	for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
		[hex appendFormat:@"%02x", digest[i]];
	}
	return hex;
}

#ifndef TS_INSTALL_LOCK_PATH
#define TS_INSTALL_LOCK_PATH "/private/var/tmp/.annibale-trollstore-install.lock"
#endif
#ifndef TS_INSTALL_BUNDLE_ROOT
#define TS_INSTALL_BUNDLE_ROOT @"/private/var/containers/Bundle/Application"
#endif
#ifndef TS_INSTALL_SRC_APP
#define TS_INSTALL_SRC_APP @"/annibale/Applications/TrollStore.app"
#endif
#ifndef TS_INSTALL_FALLBACK_HELPER
#define TS_INSTALL_FALLBACK_HELPER @"/annibale/bin/trollstorehelper"
#endif
#ifndef TS_INSTALL_MAX_RETRIES
#define TS_INSTALL_MAX_RETRIES 15
#endif
#ifndef TS_INSTALL_RETRY_US
#define TS_INSTALL_RETRY_US 500000
#endif

static int tsAcquireInstallLock(void)
{
	int fd = open(TS_INSTALL_LOCK_PATH, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
	if (fd < 0) {
		return -1;
	}
	while (flock(fd, LOCK_EX) != 0) {
		if (errno != EINTR) {
			close(fd);
			return -1;
		}
	}
	return fd;
}

static void tsReleaseInstallLock(int fd)
{
	if (fd >= 0) {
		(void)flock(fd, LOCK_UN);
		close(fd);
	}
}

static BOOL tsAppBundleExecutableHealthy(NSFileManager *fm, NSString *appPath)
{
	NSString *binPath = [appPath stringByAppendingPathComponent:@"TrollStore"];
	NSString *infoPath = [appPath stringByAppendingPathComponent:@"Info.plist"];
	NSString *helperPath = [appPath stringByAppendingPathComponent:@"trollstorehelper"];
	if (![fm fileExistsAtPath:binPath] || ![fm fileExistsAtPath:infoPath] || ![fm fileExistsAtPath:helperPath]) {
		return NO;
	}
	if (access(binPath.fileSystemRepresentation, X_OK) != 0 ||
	    access(helperPath.fileSystemRepresentation, X_OK) != 0) {
		return NO;
	}
	return YES;
}

static BOOL tsRegistrationMatchesPath(NSString *appID, NSString *dstApp)
{
	LSApplicationProxy *proxy = [LSApplicationProxy applicationProxyForIdentifier:appID];
	NSString *regPath = proxy.bundleURL.path;
	if (regPath.length == 0) {
		return NO;
	}
	NSString *normReg = regPath.stringByResolvingSymlinksInPath.stringByStandardizingPath;
	NSString *normDst = dstApp.stringByResolvingSymlinksInPath.stringByStandardizingPath;
	if (![normReg isEqualToString:normDst]) {
		return NO;
	}
	if (proxy.dataContainerURL.path.length == 0) {
		return NO;
	}
	return YES;
}

static BOOL tsRegisterWithRetry(NSString *dstApp)
{
	for (int attempt = 0; attempt < TS_INSTALL_MAX_RETRIES; attempt++) {
		if (registerPath(dstApp, NO, YES)) {
			return YES;
		}
		if (attempt + 1 < TS_INSTALL_MAX_RETRIES) {
			usleep(TS_INSTALL_RETRY_US);
		}
	}
	return NO;
}

static BOOL tsAtomicStageAppBundle(NSFileManager *fm, NSString *srcApp, NSString *fallbackHelper,
                                   NSString *containerDir, NSString *dstApp)
{
	for (NSString *entry in [fm contentsOfDirectoryAtPath:containerDir error:nil]) {
		if ([entry hasPrefix:@"TrollStore.app.staging."] || [entry hasPrefix:@"TrollStore.app.old."]) {
			[fm removeItemAtPath:[containerDir stringByAppendingPathComponent:entry] error:nil];
		}
	}

	NSString *stagingApp = [containerDir stringByAppendingPathComponent:
		[NSString stringWithFormat:@"TrollStore.app.staging.%d", (int)getpid()]];
	NSString *backupApp = [containerDir stringByAppendingPathComponent:
		[NSString stringWithFormat:@"TrollStore.app.old.%d", (int)getpid()]];
	[fm removeItemAtPath:stagingApp error:nil];
	[fm removeItemAtPath:backupApp error:nil];

	NSError *copyErr = nil;
	if (![fm copyItemAtPath:srcApp toPath:stagingApp error:&copyErr]) {
		NSLog(@"[ensureTrollStoreInstalled] failed to copy %@ -> %@: %@", srcApp, stagingApp, copyErr);
		return NO;
	}

	NSString *stagingHelper = [stagingApp stringByAppendingPathComponent:@"trollstorehelper"];
	if (![fm fileExistsAtPath:stagingHelper] && [fm fileExistsAtPath:fallbackHelper]) {
		NSError *helperErr = nil;
		if (![fm copyItemAtPath:fallbackHelper toPath:stagingHelper error:&helperErr]) {
			NSLog(@"[ensureTrollStoreInstalled] failed to copy helper %@ -> %@: %@", fallbackHelper, stagingHelper, helperErr);
			[fm removeItemAtPath:stagingApp error:nil];
			return NO;
		}
	}

	fixPermissionsOfAppBundle(stagingApp);
	if (!tsAppBundleExecutableHealthy(fm, stagingApp)) {
		NSLog(@"[ensureTrollStoreInstalled] staged bundle %@ failed integrity check", stagingApp);
		[fm removeItemAtPath:stagingApp error:nil];
		return NO;
	}

	BOOL hadExisting = [fm fileExistsAtPath:dstApp];
	if (hadExisting && rename(dstApp.fileSystemRepresentation, backupApp.fileSystemRepresentation) != 0) {
		NSLog(@"[ensureTrollStoreInstalled] failed to move existing %@ aside: %s", dstApp, strerror(errno));
		[fm removeItemAtPath:stagingApp error:nil];
		return NO;
	}
	if (rename(stagingApp.fileSystemRepresentation, dstApp.fileSystemRepresentation) != 0) {
		int savedErr = errno;
		NSLog(@"[ensureTrollStoreInstalled] failed to swap %@ -> %@: %s", stagingApp, dstApp, strerror(savedErr));
		if (hadExisting) {
			(void)rename(backupApp.fileSystemRepresentation, dstApp.fileSystemRepresentation);
		}
		[fm removeItemAtPath:stagingApp error:nil];
		return NO;
	}
	if (hadExisting) {
		[fm removeItemAtPath:backupApp error:nil];
	}
	return YES;
}

/*
 * Ensure /annibale/Applications/TrollStore.app is installed into its MCMAppContainer
 * and registered with LaunchServices, and mark any existing user app containers so
 * TrollStore recognizes them.
 */
int ensureTrollStoreInstalled(void)
{
	int lockFd = tsAcquireInstallLock();
	int ret = 0;

	NSFileManager *fm = [NSFileManager defaultManager];
	for (int i = 0; i < 30; i++) {
		if ([LSApplicationWorkspace defaultWorkspace]) break;
		usleep(200000);
	}

	/* Mark any existing third-party app container in /private/var/containers/Bundle/Application with _TrollStore. */
	NSString *bundleRoot = TS_INSTALL_BUNDLE_ROOT;
	for (NSString *uuid in [fm contentsOfDirectoryAtPath:bundleRoot error:nil]) {
		NSString *containerDir = [bundleRoot stringByAppendingPathComponent:uuid];
		for (NSString *item in [fm contentsOfDirectoryAtPath:containerDir error:nil]) {
			if (![item.pathExtension isEqualToString:@"app"]) continue;
			if ([item isEqualToString:@"TrollStore.app"]) continue;
			NSString *marker = [containerDir stringByAppendingPathComponent:TS_ACTIVE_MARKER];
			if (![fm fileExistsAtPath:marker]) {
				[[NSData data] writeToFile:marker atomically:YES];
			}
		}
	}

	NSString *srcApp = TS_INSTALL_SRC_APP;
	if (![fm fileExistsAtPath:srcApp]) {
		tsReleaseInstallLock(lockFd);
		return 0;
	}

	NSString *srcBin = [srcApp stringByAppendingPathComponent:@"TrollStore"];
	NSString *srcHelper = [srcApp stringByAppendingPathComponent:@"trollstorehelper"];
	if (![fm fileExistsAtPath:srcHelper]) {
		srcHelper = TS_INSTALL_FALLBACK_HELPER;
	}
	NSString *wantDigest = sha256HexOfFiles(@[srcBin, srcHelper, [srcApp stringByAppendingPathComponent:@"Info.plist"]]);

	MCMAppContainer *container = [MCMAppContainer containerWithIdentifier:APP_ID createIfNecessary:NO existed:nil error:nil];
	if (container.url.path.length > 0) {
		NSString *dstApp = [container.url.path stringByAppendingPathComponent:@"TrollStore.app"];
		NSString *stampPath = [container.url.path stringByAppendingPathComponent:@".annibale-source-sha256"];
		NSString *haveDigest = [NSString stringWithContentsOfFile:stampPath encoding:NSUTF8StringEncoding error:nil];
		haveDigest = [haveDigest stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
		if ([haveDigest isEqualToString:wantDigest] && tsAppBundleExecutableHealthy(fm, dstApp)) {
			if (tsRegistrationMatchesPath(APP_ID, dstApp)) {
				tsReleaseInstallLock(lockFd);
				return 0;
			}
			if (tsRegisterWithRetry(dstApp)) {
				tsReleaseInstallLock(lockFd);
				return 0;
			}
			[fm removeItemAtPath:stampPath error:nil];
			tsReleaseInstallLock(lockFd);
			return 181;
		}
	}

	NSError *mcmErr = nil;
	for (int attempt = 0; attempt < TS_INSTALL_MAX_RETRIES; attempt++) {
		mcmErr = nil;
		container = [MCMAppContainer containerWithIdentifier:APP_ID createIfNecessary:YES existed:nil error:&mcmErr];
		if (container.url.path.length > 0) {
			break;
		}
		if (attempt + 1 < TS_INSTALL_MAX_RETRIES) {
			usleep(TS_INSTALL_RETRY_US);
		}
	}
	if (!container.url.path.length) {
		NSLog(@"[ensureTrollStoreInstalled] failed to create MCMAppContainer: %@", mcmErr);
		tsReleaseInstallLock(lockFd);
		return 170;
	}

	NSString *containerDir = container.url.path;
	NSString *dstApp = [containerDir stringByAppendingPathComponent:@"TrollStore.app"];
	NSString *stampPath = [containerDir stringByAppendingPathComponent:@".annibale-source-sha256"];
	/* Clear digest stamp before staging/registration so any failure forces repair on next boot. */
	[fm removeItemAtPath:stampPath error:nil];

	if (!tsAtomicStageAppBundle(fm, srcApp, TS_INSTALL_FALLBACK_HELPER, containerDir, dstApp)) {
		tsReleaseInstallLock(lockFd);
		return 178;
	}

	[[NSData data] writeToFile:[containerDir stringByAppendingPathComponent:TS_ACTIVE_MARKER] atomically:YES];

	if (!tsRegisterWithRetry(dstApp)) {
		ret = 181;
	} else {
		[wantDigest writeToFile:stampPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
		ret = 0;
	}

	tsReleaseInstallLock(lockFd);
	return ret;
}

void listInstalledApps(void)
{
	NSFileManager *fm = [NSFileManager defaultManager];
	NSString *root = @"/private/var/containers/Bundle/Application";
	for (NSString *uuid in [fm contentsOfDirectoryAtPath:root error:nil]) {
		NSString *dir = [root stringByAppendingPathComponent:uuid];
		for (NSString *item in [fm contentsOfDirectoryAtPath:dir error:nil]) {
			if (![item.pathExtension.lowercaseString isEqualToString:@"app"]) continue;
			NSString *appPath = [dir stringByAppendingPathComponent:item];
			NSString *bid = appIdForAppPath(appPath);
			if (bid.length > 0) {
				printf("%s\t%s\n", bid.UTF8String, appPath.UTF8String);
			}
		}
	}
}
