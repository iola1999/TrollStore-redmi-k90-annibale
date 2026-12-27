// Host ASan+UBSan regression test for RootHelper/uicache.m install/upgrade/locking contracts.
#import <Foundation/Foundation.h>
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include <unistd.h>

#define LSApplicationProxy TestLSApplicationProxy
#define LSApplicationWorkspace TestLSApplicationWorkspace

static NSString *gTestRoot;
static NSString *gLockPath;
static NSString *gBundleRoot;
static NSString *gSrcApp;
static NSString *gFallbackHelper;
static NSString *gContainerDir;
static NSString *gDataContainerDir;

static BOOL gAppContainerFail;
static int gAppContainerFailCount;
static BOOL gDataContainerMissing;
static int gRegisterFailCount;
static int gRegisterCalls;
static int gRegisterDelayUs;
static NSDictionary *gLastRegisteredDict;
static NSString *gProxyBundlePath;
static NSString *gProxyDataPath;

struct shared_race_state {
	_Atomic int active;
	_Atomic int max_active;
	_Atomic int total_runs;
};
static struct shared_race_state *gSharedRace;

#define TS_INSTALL_LOCK_PATH gLockPath.fileSystemRepresentation
#define TS_INSTALL_BUNDLE_ROOT gBundleRoot
#define TS_INSTALL_SRC_APP gSrcApp
#define TS_INSTALL_FALLBACK_HELPER gFallbackHelper
#define TS_INSTALL_MAX_RETRIES 3
#define TS_INSTALL_RETRY_US 1000
#define APP_ID @"com.opa334.TrollStore"
#define TS_ACTIVE_MARKER @"_TrollStore"
#define kCFCoreFoundationVersionNumber_iOS_15_0 1854.0

static uint32_t notify_post(const char *name) { (void)name; return 0; }
static BOOL isMachoFile(NSString *path) {
	NSString *name = path.lastPathComponent;
	return [name isEqualToString:@"TrollStore"] || [name isEqualToString:@"trollstorehelper"];
}
NSSet<NSString *> *immutableAppBundleIdentifiers(void) { return [NSSet set]; }
NSString *appIdForAppPath(NSString *path) { (void)path; return nil; }
NSDictionary *dumpEntitlementsFromBinaryAtPath(NSString *binaryPath) {
	(void)binaryPath;
	return @{ @"com.apple.private.security.container-required": @YES };
}

@interface MCMContainer : NSObject
@property (nonatomic, strong) NSURL *url;
+ (instancetype)containerWithIdentifier:(NSString *)identifier createIfNecessary:(BOOL)create existed:(BOOL *)existed error:(NSError **)error;
@end
@implementation MCMContainer
+ (instancetype)containerWithIdentifier:(NSString *)identifier createIfNecessary:(BOOL)create existed:(BOOL *)existed error:(NSError **)error {
	(void)identifier; (void)create; (void)existed; (void)error;
	return nil;
}
@end

@interface MCMAppContainer : MCMContainer
@end
@implementation MCMAppContainer
+ (instancetype)containerWithIdentifier:(NSString *)identifier createIfNecessary:(BOOL)create existed:(BOOL *)existed error:(NSError **)error {
	(void)identifier; (void)existed;
	if (gAppContainerFail) {
		if (error) *error = [NSError errorWithDomain:@"TestMCM" code:1 userInfo:nil];
		return nil;
	}
	if (create && gAppContainerFailCount > 0) {
		gAppContainerFailCount--;
		if (error) *error = [NSError errorWithDomain:@"TestMCM" code:2 userInfo:nil];
		return nil;
	}
	if (!create && ![[NSFileManager defaultManager] fileExistsAtPath:gContainerDir]) {
		return nil;
	}
	[[NSFileManager defaultManager] createDirectoryAtPath:gContainerDir withIntermediateDirectories:YES attributes:nil error:nil];
	MCMAppContainer *c = [MCMAppContainer new];
	c.url = [NSURL fileURLWithPath:gContainerDir];
	return c;
}
@end

@interface MCMAppDataContainer : MCMContainer
@end
@implementation MCMAppDataContainer
+ (instancetype)containerWithIdentifier:(NSString *)identifier createIfNecessary:(BOOL)create existed:(BOOL *)existed error:(NSError **)error {
	(void)identifier; (void)create; (void)existed; (void)error;
	if (gDataContainerMissing) return nil;
	[[NSFileManager defaultManager] createDirectoryAtPath:gDataContainerDir withIntermediateDirectories:YES attributes:nil error:nil];
	MCMAppDataContainer *c = [MCMAppDataContainer new];
	c.url = [NSURL fileURLWithPath:gDataContainerDir];
	return c;
}
@end

@interface MCMSharedDataContainer : MCMContainer
@end
@implementation MCMSharedDataContainer
@end
@interface MCMSystemDataContainer : MCMContainer
@end
@implementation MCMSystemDataContainer
@end
@interface MCMPluginKitPluginDataContainer : MCMContainer
@end
@implementation MCMPluginKitPluginDataContainer
@end

@interface LSApplicationProxy : NSObject
@property (nonatomic, strong) NSURL *bundleURL;
@property (nonatomic, strong) NSURL *dataContainerURL;
+ (instancetype)applicationProxyForIdentifier:(NSString *)identifier;
@end
@implementation LSApplicationProxy
+ (instancetype)applicationProxyForIdentifier:(NSString *)identifier {
	(void)identifier;
	LSApplicationProxy *p = [LSApplicationProxy new];
	if (gProxyBundlePath.length > 0) p.bundleURL = [NSURL fileURLWithPath:gProxyBundlePath];
	if (gProxyDataPath.length > 0) p.dataContainerURL = [NSURL fileURLWithPath:gProxyDataPath];
	return p;
}
@end

@interface LSApplicationWorkspace : NSObject
+ (instancetype)defaultWorkspace;
- (BOOL)registerApplicationDictionary:(NSDictionary *)dict;
- (BOOL)unregisterApplication:(NSURL *)url;
@end
@implementation LSApplicationWorkspace
+ (instancetype)defaultWorkspace {
	static LSApplicationWorkspace *ws;
	if (!ws) ws = [LSApplicationWorkspace new];
	return ws;
}
- (BOOL)registerApplicationDictionary:(NSDictionary *)dict {
	if (gSharedRace) {
		int cur = atomic_fetch_add(&gSharedRace->active, 1) + 1;
		int prev = atomic_load(&gSharedRace->max_active);
		while (cur > prev && !atomic_compare_exchange_weak(&gSharedRace->max_active, &prev, cur)) {}
		usleep(40000);
		atomic_fetch_add(&gSharedRace->total_runs, 1);
		atomic_fetch_sub(&gSharedRace->active, 1);
	}
	gRegisterCalls++;
	if (gRegisterDelayUs > 0) usleep((useconds_t)gRegisterDelayUs);
	if (gRegisterFailCount > 0) {
		gRegisterFailCount--;
		return NO;
	}
	gLastRegisteredDict = [dict copy];
	gProxyBundlePath = dict[@"Path"];
	gProxyDataPath = dict[@"Container"];
	return YES;
}
- (BOOL)unregisterApplication:(NSURL *)url { (void)url; return YES; }
@end

#include "../RootHelper/uicache.m"

static void writeSrcApp(NSString *versionStr) {
	NSFileManager *fm = [NSFileManager defaultManager];
	[fm removeItemAtPath:gSrcApp error:nil];
	assert([fm createDirectoryAtPath:gSrcApp withIntermediateDirectories:YES attributes:nil error:nil]);
	NSString *bin = [gSrcApp stringByAppendingPathComponent:@"TrollStore"];
	NSString *helper = [gSrcApp stringByAppendingPathComponent:@"trollstorehelper"];
	NSString *info = [gSrcApp stringByAppendingPathComponent:@"Info.plist"];
	assert([[@"BIN-" stringByAppendingString:versionStr] writeToFile:bin atomically:YES encoding:NSUTF8StringEncoding error:nil]);
	assert([[@"HELPER-" stringByAppendingString:versionStr] writeToFile:helper atomically:YES encoding:NSUTF8StringEncoding error:nil]);
	NSDictionary *plist = @{
		@"CFBundleIdentifier": APP_ID,
		@"CFBundleExecutable": @"TrollStore",
		@"CFBundleVersion": versionStr,
	};
	assert([plist writeToFile:info atomically:YES]);
	/* Deliberately strip execute bits in source to prove fixPermissionsOfAppBundle sets 0755. */
	chmod(bin.fileSystemRepresentation, 0644);
	chmod(helper.fileSystemRepresentation, 0644);
}

static mode_t modeOf(NSString *path) {
	struct stat st;
	assert(lstat(path.fileSystemRepresentation, &st) == 0);
	return st.st_mode & 07777;
}

static void *
raceWorker(void *arg)
{
	int *rcOut = (int *)arg;
	@autoreleasepool {
		*rcOut = ensureTrollStoreInstalled();
	}
	return NULL;
}

int main(void) {
	@autoreleasepool {
		NSFileManager *fm = [NSFileManager defaultManager];
		NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:
			[NSString stringWithFormat:@"ts-uicache-test-%d", (int)getpid()]];
		[fm removeItemAtPath:tmp error:nil];
		assert([fm createDirectoryAtPath:tmp withIntermediateDirectories:YES attributes:nil error:nil]);

		gTestRoot = tmp;
		gLockPath = [tmp stringByAppendingPathComponent:@".install.lock"];
		gBundleRoot = [tmp stringByAppendingPathComponent:@"Bundle/Application"];
		gSrcApp = [tmp stringByAppendingPathComponent:@"annibale/TrollStore.app"];
		gFallbackHelper = [tmp stringByAppendingPathComponent:@"annibale/trollstorehelper"];
		gContainerDir = [gBundleRoot stringByAppendingPathComponent:@"UUID-TS"];
		gDataContainerDir = [tmp stringByAppendingPathComponent:@"Data/Application/UUID-DATA"];
		assert([fm createDirectoryAtPath:gBundleRoot withIntermediateDirectories:YES attributes:nil error:nil]);

		writeSrcApp(@"1.0");
		NSString *dstApp = [gContainerDir stringByAppendingPathComponent:@"TrollStore.app"];
		NSString *stampPath = [gContainerDir stringByAppendingPathComponent:@".annibale-source-sha256"];

		/* 1. Fail closed when containermanagerd cannot resolve data container for containerized app. */
		gDataContainerMissing = YES;
		gRegisterCalls = 0;
		assert(ensureTrollStoreInstalled() == 181);
		assert(gRegisterCalls == 0);
		assert(![fm fileExistsAtPath:stampPath]);
		assert([fm fileExistsAtPath:dstApp]);
		gDataContainerMissing = NO;

		/* 2. Fail closed when registerPath fails all retries: stamp MUST NOT be written. */
		gRegisterFailCount = 10;
		gRegisterCalls = 0;
		assert(ensureTrollStoreInstalled() == 181);
		assert(gRegisterCalls == TS_INSTALL_MAX_RETRIES);
		assert(![fm fileExistsAtPath:stampPath]);

		/* 3. Transient early-boot failures (MCM fails once, register fails once) succeed via bounded retry. */
		gAppContainerFailCount = 1;
		gRegisterFailCount = 1;
		gRegisterCalls = 0;
		assert(ensureTrollStoreInstalled() == 0);
		assert(gRegisterCalls == 2);
		assert([fm fileExistsAtPath:stampPath]);
		assert(gLastRegisteredDict[@"Container"] != nil);
		assert([gLastRegisteredDict[@"EnvironmentVariables"][@"HOME"] isEqualToString:gDataContainerDir]);
		assert(modeOf(dstApp) == 0755);
		assert(modeOf([dstApp stringByAppendingPathComponent:@"TrollStore"]) == 0755);
		assert(modeOf([dstApp stringByAppendingPathComponent:@"trollstorehelper"]) == 0755);
		assert(modeOf([dstApp stringByAppendingPathComponent:@"Info.plist"]) == 0644);
		/* Zero leftover staging/backup dirs. */
		for (NSString *e in [fm contentsOfDirectoryAtPath:gContainerDir error:nil]) {
			assert(![e hasPrefix:@"TrollStore.app.staging."] && ![e hasPrefix:@"TrollStore.app.old."]);
		}

		/* 4. Healthy fast path does not re-register. */
		gRegisterCalls = 0;
		assert(ensureTrollStoreInstalled() == 0);
		assert(gRegisterCalls == 0);

		/* 5. Stale LS (missing dataContainerURL or wrong bundleURL) triggers re-registration on fast path. */
		gProxyDataPath = nil;
		gRegisterCalls = 0;
		assert(ensureTrollStoreInstalled() == 0);
		assert(gRegisterCalls == 1);
		gProxyBundlePath = @"/stale/path/TrollStore.app";
		gRegisterCalls = 0;
		assert(ensureTrollStoreInstalled() == 0);
		assert(gRegisterCalls == 1);

		/* 6. Damaged binary permission (0644) on fast path triggers full atomic re-stage + repair. */
		chmod([dstApp stringByAppendingPathComponent:@"TrollStore"].fileSystemRepresentation, 0644);
		gRegisterCalls = 0;
		assert(ensureTrollStoreInstalled() == 0);
		assert(gRegisterCalls == 1);
		assert(modeOf([dstApp stringByAppendingPathComponent:@"TrollStore"]) == 0755);

		/* 7. Upgrade with new Info.plist / binary clears old stamp before registering; failed upgrade leaves no stamp. */
		writeSrcApp(@"2.0");
		gRegisterFailCount = 10;
		assert(ensureTrollStoreInstalled() == 181);
		assert(![fm fileExistsAtPath:stampPath]);
		gRegisterFailCount = 0;
		assert(ensureTrollStoreInstalled() == 0);
		assert([fm fileExistsAtPath:stampPath]);
		NSDictionary *installedPlist = [NSDictionary dictionaryWithContentsOfFile:[dstApp stringByAppendingPathComponent:@"Info.plist"]];
		assert([installedPlist[@"CFBundleVersion"] isEqualToString:@"2.0"]);

		/* 8. Concurrent open()+flock() serialization prevents boot race between register-system and watch. */
		struct shared_race_state raceState;
		atomic_store(&raceState.active, 0);
		atomic_store(&raceState.max_active, 0);
		atomic_store(&raceState.total_runs, 0);
		gSharedRace = &raceState;
		writeSrcApp(@"3.0");
		int rc1 = -1, rc2 = -1;
		pthread_t t1, t2;
		assert(pthread_create(&t1, NULL, raceWorker, &rc1) == 0);
		assert(pthread_create(&t2, NULL, raceWorker, &rc2) == 0);
		assert(pthread_join(t1, NULL) == 0);
		assert(pthread_join(t2, NULL) == 0);
		assert(rc1 == 0 && rc2 == 0);
		assert(atomic_load(&raceState.max_active) == 1);
		/* Second serialized caller observes the freshly written stamp and healthy registration -> 1 total registration. */
		assert(atomic_load(&raceState.total_runs) == 1);
		gSharedRace = NULL;

		[fm removeItemAtPath:tmp error:nil];
		puts("PASS: uicache flock serialization, atomic staging, permissions, fail-closed container, stamp-after-register");
	}
	return 0;
}
