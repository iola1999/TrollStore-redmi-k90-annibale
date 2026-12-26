// Run with tests/test-ipa-file.sh on macOS.
#import "TSIPAFile.h"
#import <unistd.h>

// Foundation may ignore TMPDIR on macOS. Keep the inbox inside this test's directory.
NSString *TestTemporaryDirectory(void)
{
	return NSProcessInfo.processInfo.environment[@"TMPDIR"];
}

static NSString *readPath(TSIPAFile *file, BOOL expectSuccess)
{
	__block NSString *result = nil;
	NSError *error = [file readWithAccessor:^NSError *(NSString *path) {
		result = path;
		assert([[@"first" dataUsingEncoding:NSUTF8StringEncoding] isEqual:[NSData dataWithContentsOfFile:path]]);
		return nil;
	}];
	assert((error == nil) == expectSuccess && (result != nil) == expectSuccess);
	return result;
}

int main(int argc, char **argv)
{
	@autoreleasepool {
		NSFileManager *fm = NSFileManager.defaultManager;
		NSString *tmp = NSTemporaryDirectory();
		NSString *dir = [tmp stringByAppendingPathComponent:[NSBundle.mainBundle.bundleIdentifier stringByAppendingString:@"-Inbox"]];
		assert([fm createDirectoryAtPath:dir withIntermediateDirectories:NO attributes:nil error:nil]);
		NSString *path = [dir stringByAppendingPathComponent:@"selected.ipa"];
		NSURL *url = [NSURL fileURLWithPath:path];
		NSData *contents = [@"first" dataUsingEncoding:NSUTF8StringEncoding];
		assert([contents writeToURL:url atomically:YES]);
		@autoreleasepool {
			TSIPAFile *direct = [[TSIPAFile alloc] initWithURL:url openInPlace:YES];
			assert([readPath(direct, YES).stringByResolvingSymlinksInPath isEqual:path.stringByResolvingSymlinksInPath]);
			assert([fm fileExistsAtPath:path]);
		}
		assert([fm fileExistsAtPath:path]);
		NSString *userPath = [tmp stringByAppendingPathComponent:@"Downloads/Inbox/personal.tipa"];
		assert([fm createDirectoryAtPath:userPath.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil]);
		assert([contents writeToFile:userPath atomically:YES]);
		NSString *kept;
		@autoreleasepool {
			TSIPAFile *original = [[TSIPAFile alloc] initWithURL:[NSURL fileURLWithPath:userPath] openInPlace:YES];
			TSIPAFile *imported = [[TSIPAFile alloc] initWithURL:url openInPlace:NO];
			readPath(original, YES);
			kept = readPath(imported, YES);
			assert(![fm fileExistsAtPath:path]);
			if (argc > 1) sleep(atoi(argv[1]));
			assert([contents writeToURL:url atomically:YES]);
			assert([kept isEqual:readPath(imported, YES)]);
			readPath(original, YES);
			assert([[@"other" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:userPath atomically:YES]);
			readPath(original, NO);
		}
		assert(![fm fileExistsAtPath:kept]);
		assert([fm fileExistsAtPath:path] && [fm fileExistsAtPath:userPath]);
		puts("PASS: in-place read, replacement, imported copy, cleanup and original preservation");
	}
	return 0;
}
