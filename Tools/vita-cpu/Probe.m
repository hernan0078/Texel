#import <UIKit/UIKit.h>
#import <dlfcn.h>

typedef double (*Workload)(int, uint32_t, char *, size_t);

static BOOL compare(void) {
    NSArray<NSString *> *names = @[@"VitaReference", @"VitaCandidate"];
    Workload run[2];
    for (int i = 0; i < 2; ++i) {
        NSString *path = [NSBundle.mainBundle.privateFrameworksPath
            stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.framework/%@", names[i], names[i]]];
        void *library = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
        if (!library || !(run[i] = (Workload)dlsym(library, "vita_workload"))) {
            NSLog(@"vita-cpu load failed %s", dlerror());
            return NO;
        }
    }
    // Four runs per engine and workload, alternating which version goes first.
    int order[] = {0, 1, 1, 0, 1, 0, 0, 1};
    for (int i = 0; i < 8; ++i) {
        for (int thumb = 0; thumb <= 1; ++thumb) {
            char error[256] = {};
            double rate = run[order[i]](thumb, 30000000, error, sizeof(error));
            if (rate < 0) {
                NSLog(@"vita-cpu failed %@ %d %s", names[order[i]], thumb, error);
                return NO;
            }
            NSLog(@"vita-cpu engine=%@ workload=%@ MIPS=%.3f thermal=%ld", names[order[i]],
                  thumb ? @"thumb-memory" : @"arm-alu", rate, (long)NSProcessInfo.processInfo.thermalState);
        }
    }
    return YES;
}

@interface ProbeScene : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation ProbeScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [UIViewController new];
    [self.window makeKeyAndVisible];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL passed = compare();
        NSLog(@"vita-cpu result=%@", passed ? @"pass" : @"fail");
        exit(passed ? 0 : 1);
    });
}
@end

@interface Probe : UIResponder <UIApplicationDelegate>
@end
@implementation Probe
- (UISceneConfiguration *)application:(UIApplication *)app configurationForConnectingSceneSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    UISceneConfiguration *config = [[UISceneConfiguration alloc] initWithName:nil sessionRole:session.role];
    config.delegateClass = ProbeScene.class;
    return config;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass([Probe class])); }
}
