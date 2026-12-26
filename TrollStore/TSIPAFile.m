#import "TSIPAFile.h"
#import <sys/stat.h>

@implementation TSIPAFile {
	NSURL *_url;
	NSURL *_ownedFile;
	BOOL _scoped;
	BOOL _imported;
	BOOL _identified;
	struct stat _original;
}

- (instancetype)initWithURL:(NSURL *)url openInPlace:(BOOL)openInPlace
{
	self = [super init];
	if (self) {
		_url = url;
		_scoped = [url startAccessingSecurityScopedResource];
		_imported = !openInPlace;
	}
	return self;
}

- (void)dealloc
{
	if (_ownedFile) {
		[[NSFileManager defaultManager] removeItemAtURL:_ownedFile error:nil];
	}
	if (_scoped) {
		[_url stopAccessingSecurityScopedResource];
	}
}

/* UIKit can still import a copy for providers that cannot open in place. Only
 * take ownership inside the receiving app's own incoming directories. */
- (NSError *)keepIncomingCopy
{
	NSString *parent = _url.URLByDeletingLastPathComponent.URLByResolvingSymlinksInPath.path;
	NSString *tmp = NSTemporaryDirectory().stringByResolvingSymlinksInPath;
	NSString *name = [NSBundle.mainBundle.bundleIdentifier stringByAppendingString:@"-Inbox"];
	NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
	if (![parent isEqualToString:[docs.stringByResolvingSymlinksInPath stringByAppendingPathComponent:@"Inbox"]] &&
	    !(name && [parent isEqualToString:[tmp stringByAppendingPathComponent:name]])) {
		return nil;
	}
	struct stat source;
	if (lstat(_url.fileSystemRepresentation, &source) != 0) {
		return [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
	}
	if (!S_ISREG(source.st_mode)) {
		return [NSError errorWithDomain:NSPOSIXErrorDomain code:EINVAL userInfo:nil];
	}
	NSURL *dest = [NSURL fileURLWithPath:[tmp stringByAppendingPathComponent:
	    [NSUUID.UUID.UUIDString stringByAppendingPathExtension:_url.pathExtension]]];
	NSError *error = nil;
	if (![[NSFileManager defaultManager] moveItemAtURL:_url toURL:dest error:&error]) {
		return error;
	}
	_ownedFile = dest;
	return nil;
}

/* Coordinate each read separately. Holding a claim while the alert is on screen
 * would block edits by Files for as long as the user takes to decide. */
- (NSError *)readWithAccessor:(NSError *(^)(NSString *path))accessor
{
	if (_imported && !_ownedFile) {
		NSError *error = [self keepIncomingCopy];
		if (error) return error;
	}
	NSFileCoordinator *coordinator = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
	NSError *coordinationError = nil;
	__block NSError *readError = nil;
	[coordinator coordinateReadingItemAtURL:_ownedFile ?: _url options:NSFileCoordinatorReadingWithoutChanges
	                                  error:&coordinationError byAccessor:^(NSURL *url) {
		struct stat current;
		if (lstat(url.fileSystemRepresentation, &current) != 0) {
			readError = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
			return;
		}
		if (!S_ISREG(current.st_mode)) {
			readError = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadUnsupportedSchemeError userInfo:nil];
			return;
		}
		if (self->_identified && (self->_original.st_dev != current.st_dev || self->_original.st_ino != current.st_ino ||
		    self->_original.st_size != current.st_size || self->_original.st_mtimespec.tv_sec != current.st_mtimespec.tv_sec ||
		    self->_original.st_mtimespec.tv_nsec != current.st_mtimespec.tv_nsec ||
		    self->_original.st_ctimespec.tv_sec != current.st_ctimespec.tv_sec ||
		    self->_original.st_ctimespec.tv_nsec != current.st_ctimespec.tv_nsec)) {
			readError = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadUnknownError
			    userInfo:@{NSLocalizedDescriptionKey: @"The selected file changed. Open it again to review the new version."}];
			return;
		}
		self->_original = current;
		self->_identified = YES;
		readError = accessor(url.path);
	}];
	return coordinationError ?: readError;
}
@end
