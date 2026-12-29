// Private Notes API adapter. Used only in the short-lived rendering worker.
// The worker receives COPIES, never a live Notes attachment or managed object.
#import "NotesBridge.h"
#import <CoreData/CoreData.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>

static NSString *snapshotRoot;
static BOOL InsideCopy(NSURL *url) {
    NSString *p = url.URLByResolvingSymlinksInPath.path;
    return [p isEqual:snapshotRoot] || [p hasPrefix:[snapshotRoot stringByAppendingString:@"/"]];
}

// File coordination talks to an XPC service unavailable in some command
// sandboxes. Immutable, private snapshots have no competing editor and need no
// coordination. This process-local adapter permits reads ONLY inside the copy.
@interface NSFileCoordinator (InkSnapshot)
- (void)ink_read:(NSURL *)url options:(NSFileCoordinatorReadingOptions)options
          error:(NSError **)error byAccessor:(void (^)(NSURL *))accessor;
@end
@implementation NSFileCoordinator (InkSnapshot)
- (void)ink_read:(NSURL *)url options:(NSFileCoordinatorReadingOptions)options
          error:(NSError **)error byAccessor:(void (^)(NSURL *))accessor {
    if (InsideCopy(url)) { accessor(url); }
    else if (error) { *error = [NSError errorWithDomain:@"InkPort" code:1
        userInfo:@{NSLocalizedDescriptionKey:@"Decoder attempted to read outside its snapshot."}]; }
}
@end

// The native reader asks for this small, read-only attachment interface. No
// persistent store is attached to this context and it is never saved.
@interface InkAttachment : NSObject
@property NSURL *bundle;
@property NSManagedObjectContext *context;
@end
@implementation InkAttachment
- (id)note { return self; }
- (id)account { return nil; }
- (id)managedObjectContext { return self.context; }
- (BOOL)isPasswordProtected { return NO; }
- (BOOL)isPasswordProtectedAndLocked { return NO; }
- (id)attachmentModel { return self; }
- (id)paperBundleModel { return self; }
- (id)paperBundleURL { return self.bundle; }
- (id)paperBundleDatabaseSubdirectoryURL { return [self.bundle URLByAppendingPathComponent:@"Database"]; }
- (id)paperBundleAssetsSubdirectoryURL { return [self.bundle URLByAppendingPathComponent:@"Assets.bundle"]; }
- (id)paperCoherenceContextURL { return [self.bundle URLByAppendingPathComponent:@"Context"]; }
- (id)identifier { return self.bundle.lastPathComponent.stringByDeletingPathExtension; }
- (id)loggingDescription { return @"InkPort snapshot attachment"; }
@end

// Both readers need the guarded snapshot and framework, but only the
// legacy reader needs to decode the attachment through drawingsForAttachment:.
static BOOL PrepareSnapshot(NSString *bundlePath, NSString *root, NSError **error) {
    snapshotRoot = [NSURL fileURLWithPath:root].URLByResolvingSymlinksInPath.path;
    NSString *marker = [snapshotRoot stringByAppendingPathComponent:@".ink-export-snapshot"];
    NSURL *bundle = [NSURL fileURLWithPath:bundlePath];
    NSString *live = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Group Containers/group.com.apple.notes"];
    if (![NSFileManager.defaultManager fileExistsAtPath:marker] || !InsideCopy(bundle)
        || [snapshotRoot hasPrefix:live] || [snapshotRoot isEqual:@"/"]) {
        if (error) *error = [NSError errorWithDomain:@"InkPort" code:2
            userInfo:@{NSLocalizedDescriptionKey:@"The decoder accepts only private exporter snapshots."}];
        return NO;
    }
    static dispatch_once_t once;
    static void *library;
    dispatch_once(&once, ^{
        library = dlopen("/System/Library/PrivateFrameworks/NotesShared.framework/NotesShared", RTLD_LAZY);
        method_exchangeImplementations(
            class_getInstanceMethod(NSFileCoordinator.class, @selector(coordinateReadingItemAtURL:options:error:byAccessor:)),
            class_getInstanceMethod(NSFileCoordinator.class, @selector(ink_read:options:error:byAccessor:)));
    });
    if (!library && error) {
        *error = [NSError errorWithDomain:@"InkPort" code:3
            userInfo:@{NSLocalizedDescriptionKey:@"The Notes framework is unavailable."}];
    }
    return library != NULL;
}

NSArray *InkReadPaper(NSString *bundlePath, NSString *root, NSError **error) {
    if (!PrepareSnapshot(bundlePath, root, error)) return nil;
    @try {
        NSURL *bundle = [NSURL fileURLWithPath:bundlePath];
        Class cls = NSClassFromString(@"ICSystemPaperDrawingsHelper");
        SEL selector = sel_registerName("drawingsForAttachment:");
        if (!cls || ![cls respondsToSelector:selector]) {
            @throw [NSException exceptionWithName:@"UnsupportedNotesVersion"
                reason:@"This macOS version does not provide the tested Notes Paper reader." userInfo:nil];
        }
        InkAttachment *attachment = [InkAttachment new];
        attachment.bundle = bundle;
        attachment.context = [[NSManagedObjectContext alloc] initWithConcurrencyType:NSPrivateQueueConcurrencyType];
        id drawings = ((id (*)(id, SEL, id))objc_msgSend)(cls, selector, attachment);
        if (![drawings isKindOfClass:NSArray.class] || [drawings count] == 0) {
            @throw [NSException exceptionWithName:@"NoStrokes"
                reason:@"No ink was decoded. Open this note in Notes to finish syncing, then retry. Shapes without ink are not supported." userInfo:nil];
        }
        return drawings;
    } @catch (NSException *exception) {
        if (error) *error = [NSError errorWithDomain:@"InkPort" code:3
            userInfo:@{NSLocalizedDescriptionKey:exception.reason ?: @"The native Paper reader failed."}];
        return nil;
    }
}

void *InkCreatePaperContext(NSString *path, NSString *root, NSError **error) {
    if (!PrepareSnapshot(path, root, error)) return NULL;
    @try {
        Class cls=NSClassFromString(@"NotesShared.ICSystemPaperDocument");
        SEL initializer=sel_registerName("initWithPaperAttachment:");
        if(!cls || ![cls instancesRespondToSelector:initializer]) {
            @throw [NSException exceptionWithName:@"UnsupportedNotesVersion" reason:@"The full Paper reader is unavailable on this macOS version." userInfo:nil];
        }
        InkAttachment *attachment=[InkAttachment new];
        attachment.bundle=[NSURL fileURLWithPath:path];
        attachment.context=[[NSManagedObjectContext alloc]initWithConcurrencyType:NSPrivateQueueConcurrencyType];
        id document=((id(*)(id,SEL,id))objc_msgSend)([cls alloc],initializer,attachment);
        id context=((id(*)(id,SEL))objc_msgSend)(document,sel_registerName("coherenceContext"));
        if(!context) @throw [NSException exceptionWithName:@"NoContext" reason:@"Could not create a read context for the copied Paper canvas." userInfo:nil];
        return (__bridge_retained void*)context;
    } @catch(NSException *exception) {
        if(error)*error=[NSError errorWithDomain:@"InkPort" code:4 userInfo:@{NSLocalizedDescriptionKey:exception.reason ?: @"The full Paper reader failed."}];
        return NULL;
    }
}
