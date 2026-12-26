#import "TSInstallationController.h"

#import "TSApplicationsManager.h"
#import "TSAppInfo.h"
#import "TSIPAOpenTiming.h"
#import "TSIPAFile.h"
#import <TSUtil.h>
#import <TSPresentationDelegate.h>

extern NSUserDefaults* trollStoreUserDefaults(void);

@implementation TSInstallationController

+ (void)installFile:(TSIPAFile *)file forceInstall:(BOOL)force completion:(void (^)(BOOL, NSError*))completionBlock
{
	dispatch_async(dispatch_get_main_queue(), ^
	{
		[TSPresentationDelegate startActivity:@"Installing"];
		dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^
		{
			__block NSString *log = nil;
			__block int ret = -1;
			NSError *error = [file readWithAccessor:^NSError *(NSString *path) {
				ret = [[TSApplicationsManager sharedInstance] installIpa:path force:force log:&log];
				return ret == 0 ? nil : [[TSApplicationsManager sharedInstance] errorForCode:ret];
			}];

			NSLog(@"installed app! ret:%d, error: %@", ret, error);

			dispatch_async(dispatch_get_main_queue(), ^
			{
				[TSPresentationDelegate stopActivityWithCompletion:^
				{
					if (ret == 0) {
						// success
						if(completionBlock) completionBlock(YES, nil);
					} else if (ret == 171) {
						// recoverable error
						UIAlertController* errorAlert = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Install Error %d", ret] message:[error localizedDescription] preferredStyle:UIAlertControllerStyleAlert];
						UIAlertAction* closeAction = [UIAlertAction actionWithTitle:@"Close" style:UIAlertActionStyleDefault handler:^(UIAlertAction* action)
						{
							if(completionBlock) completionBlock(NO, error);
						}];
						[errorAlert addAction:closeAction];

						UIAlertAction* forceInstallAction = [UIAlertAction actionWithTitle:@"Force Installation" style:UIAlertActionStyleDefault handler:^(UIAlertAction* action)
						{
							[self installFile:file forceInstall:YES completion:completionBlock];
						}];
						[errorAlert addAction:forceInstallAction];

						[TSPresentationDelegate presentViewController:errorAlert animated:YES completion:nil];
					} else if (ret == 182) {
						// non-fatal informative message
						UIAlertController* rebootNotification = [UIAlertController alertControllerWithTitle:@"Reboot Required" message:[error localizedDescription] preferredStyle:UIAlertControllerStyleAlert];
						UIAlertAction* closeAction = [UIAlertAction actionWithTitle:@"Close" style:UIAlertActionStyleCancel handler:^(UIAlertAction* action)
						{
							if(completionBlock) completionBlock(YES, nil);
						}];
						[rebootNotification addAction:closeAction];

						UIAlertAction* rebootAction = [UIAlertAction actionWithTitle:@"Reboot Now" style:UIAlertActionStyleDefault handler:^(UIAlertAction* action)
						{
							if(completionBlock) completionBlock(YES, nil);
							spawnRoot(rootHelperPath(), @[@"reboot"], nil, nil);
						}];
						[rebootNotification addAction:rebootAction];

						[TSPresentationDelegate presentViewController:rebootNotification animated:YES completion:nil];
					} else if (ret == 184) {
						// warning
						UIAlertController* warningAlert = [UIAlertController alertControllerWithTitle:@"Warning" message:[error localizedDescription] preferredStyle:UIAlertControllerStyleAlert];
						UIAlertAction* closeAction = [UIAlertAction actionWithTitle:@"Close" style:UIAlertActionStyleCancel handler:^(UIAlertAction* action)
						{
							if(completionBlock) completionBlock(YES, nil);
						}];
						[warningAlert addAction:closeAction];

						[TSPresentationDelegate presentViewController:warningAlert animated:YES completion:nil];
					} else {
						NSString *title = ret == -1 ? @"Install Error" : [NSString stringWithFormat:@"Install Error %d", ret];
						UIAlertController* errorAlert = [UIAlertController alertControllerWithTitle:title message:error.localizedDescription preferredStyle:UIAlertControllerStyleAlert];
						UIAlertAction* closeAction = [UIAlertAction actionWithTitle:@"Close" style:UIAlertActionStyleDefault handler:nil];
						[errorAlert addAction:closeAction];

						UIAlertAction* copyLogAction = [UIAlertAction actionWithTitle:@"Copy Debug Log" style:UIAlertActionStyleDefault handler:^(UIAlertAction* action)
						{
							UIPasteboard* pasteboard = [UIPasteboard generalPasteboard];
							pasteboard.string = log;
						}];
						if (log.length) [errorAlert addAction:copyLogAction];

						[TSPresentationDelegate presentViewController:errorAlert animated:YES completion:nil];

						if(completionBlock) completionBlock(NO, error);
					}
				}];
			});
		});
	});
}

+ (void)openIPAAtURL:(NSURL *)url openInPlace:(BOOL)openInPlace
{
	unsigned int timingID = 0;
#if HACKIOS_IPA_OPEN_TIMING
	timingID = TSNextIPAOpenTimingID();
	TSLogIPAOpenTiming(timingID, "file-url-received");
	TSLogIPAOpenTiming(timingID, openInPlace ? "open-in-place" : "imported");
#endif
	TSIPAFile *file = [[TSIPAFile alloc] initWithURL:url openInPlace:openInPlace];
	TSLogIPAOpenTiming(timingID, "security-scope-returned");
	[self presentFile:file remote:NO timingID:timingID completion:nil];
}

+ (void)presentFile:(TSIPAFile *)file remote:(BOOL)remoteInstall timingID:(unsigned int)timingID completion:(void (^)(BOOL, NSError*))completionBlock
{
	NSNumber* installAlertConfigurationNum = [trollStoreUserDefaults() objectForKey:@"installAlertConfiguration"];
	NSUInteger installAlertConfiguration = 0;
	if(installAlertConfigurationNum)
	{
		installAlertConfiguration = installAlertConfigurationNum.unsignedIntegerValue;
		if(installAlertConfiguration > 2)
		{
			// broken pref? revert to 0
			installAlertConfiguration = 0;
		}
	}

	// Check if user disabled alert for this kind of install
	if(installAlertConfiguration > 0)
	{
		if(installAlertConfiguration == 2 || (installAlertConfiguration == 1 && !remoteInstall))
		{
			[self installFile:file forceInstall:NO completion:completionBlock];
			return;
		}
	}

	TSLogIPAOpenTiming(timingID, "preview-enqueued");
	dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
		__block TSAppInfo *appInfo = nil;
		NSError *error = [file readWithAccessor:^NSError *(NSString *path) {
			appInfo = [[TSAppInfo alloc] initWithIPAPath:path];
#if HACKIOS_IPA_OPEN_TIMING
			appInfo.ipaOpenTimingID = timingID;
#endif
			TSLogIPAOpenTiming(timingID, "preview-started");
			return [appInfo sync_loadInfo];
		}];
		TSLogIPAOpenTiming(timingID, error ? "preview-failed" : "preview-ready");
		dispatch_async(dispatch_get_main_queue(), ^
		{
			TSLogIPAOpenTiming(timingID, "main-queue-entered");
			if(!error)
			{
				UIAlertController* installAlert = [UIAlertController alertControllerWithTitle:@"" message:@"" preferredStyle:UIAlertControllerStyleAlert];
				installAlert.attributedTitle = [appInfo detailedInfoTitle];
				installAlert.attributedMessage = [appInfo detailedInfoDescription];
				UIAlertAction* installAction = [UIAlertAction actionWithTitle:@"Install" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action)
				{
					[self installFile:file forceInstall:NO completion:completionBlock];
				}];
				[installAlert addAction:installAction];

				UIAlertAction* cancelAction = [UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction* action)
				{
					if(completionBlock) completionBlock(NO, nil);
				}];
				[installAlert addAction:cancelAction];

#if HACKIOS_IPA_OPEN_TIMING
				TSLogIPAOpenTiming(timingID, "confirmation-present-requested");
				[TSPresentationDelegate presentViewController:installAlert animated:YES completion:timingID ? ^{
					TSLogIPAOpenTiming(timingID, "confirmation-transition-complete");
				} : nil];
#else
				[TSPresentationDelegate presentViewController:installAlert animated:YES completion:nil];
#endif
			}
			else
			{
				UIAlertController* errorAlert = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Parse Error %ld", error.code] message:error.localizedDescription preferredStyle:UIAlertControllerStyleAlert];
				UIAlertAction* closeAction = [UIAlertAction actionWithTitle:@"Close" style:UIAlertActionStyleDefault handler:nil];
				[errorAlert addAction:closeAction];

				[TSPresentationDelegate presentViewController:errorAlert animated:YES completion:nil];
				if (completionBlock) completionBlock(NO, error);
			}
		});
	});
}

+ (void)handleAppInstallFromRemoteURL:(NSURL*)remoteURL completion:(void (^)(BOOL, NSError*))completionBlock
{
	NSURLRequest* downloadRequest = [NSURLRequest requestWithURL:remoteURL];

	dispatch_async(dispatch_get_main_queue(), ^
	{
		NSURLSessionDownloadTask* downloadTask = [NSURLSession.sharedSession downloadTaskWithRequest:downloadRequest completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error)
		{
			dispatch_async(dispatch_get_main_queue(), ^
			{
				[TSPresentationDelegate stopActivityWithCompletion:^
				{
					if(error)
					{
						UIAlertController* errorAlert = [UIAlertController alertControllerWithTitle:@"Error" message:[NSString stringWithFormat:@"Error downloading app: %@", error] preferredStyle:UIAlertControllerStyleAlert];
						UIAlertAction* closeAction = [UIAlertAction actionWithTitle:@"Close" style:UIAlertActionStyleDefault handler:nil];
						[errorAlert addAction:closeAction];

						[TSPresentationDelegate presentViewController:errorAlert animated:YES completion:^
						{
							if(completionBlock) completionBlock(NO, error);
						}];
					}
					else
					{
						NSString* tmpIpaPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"tmp.ipa"];
						[[NSFileManager defaultManager] removeItemAtPath:tmpIpaPath error:nil];
						[[NSFileManager defaultManager] moveItemAtPath:location.path toPath:tmpIpaPath error:nil];
						TSIPAFile *file = [[TSIPAFile alloc] initWithURL:[NSURL fileURLWithPath:tmpIpaPath] openInPlace:YES];
						[self presentFile:file remote:YES timingID:0 completion:^(BOOL success, NSError* error)
						{
							[[NSFileManager defaultManager] removeItemAtPath:tmpIpaPath error:nil];
							if(completionBlock) completionBlock(success, error);
						}];
					}
				}];
			});
		}];

		[TSPresentationDelegate startActivity:@"Downloading" withCancelHandler:^
		{
			[downloadTask cancel];
		}];

		[downloadTask resume];
	});
}

+ (void)installLdid
{
	fetchLatestLdidVersion(^(NSString* latestVersion)
	{
		if(!latestVersion) return;
		dispatch_async(dispatch_get_main_queue(), ^
		{
			NSURL* ldidURL = [NSURL URLWithString:@"https://github.com/opa334/ldid/releases/latest/download/ldid"];
			NSURLRequest* ldidRequest = [NSURLRequest requestWithURL:ldidURL];

			[TSPresentationDelegate startActivity:@"Installing ldid"];

			NSURLSessionDownloadTask* downloadTask = [NSURLSession.sharedSession downloadTaskWithRequest:ldidRequest completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error)
			{
				if(error)
				{
					UIAlertController* errorAlert = [UIAlertController alertControllerWithTitle:@"Error" message:[NSString stringWithFormat:@"Error downloading ldid: %@", error] preferredStyle:UIAlertControllerStyleAlert];
					UIAlertAction* closeAction = [UIAlertAction actionWithTitle:@"Close" style:UIAlertActionStyleDefault handler:nil];
					[errorAlert addAction:closeAction];

					dispatch_async(dispatch_get_main_queue(), ^
					{
						[TSPresentationDelegate stopActivityWithCompletion:^
						{
							[TSPresentationDelegate presentViewController:errorAlert animated:YES completion:nil];
						}];
					});
				}
				else if(location)
				{
					spawnRoot(rootHelperPath(), @[@"install-ldid", location.path, latestVersion], nil, nil);
					dispatch_async(dispatch_get_main_queue(), ^
					{
						[TSPresentationDelegate stopActivityWithCompletion:nil];
						[[NSNotificationCenter defaultCenter] postNotificationName:@"TrollStoreReloadSettingsNotification" object:nil userInfo:nil];
					});
				}
			}];

			[downloadTask resume];
		});
	});
}

@end