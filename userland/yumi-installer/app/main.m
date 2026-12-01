// SPDX-License-Identifier: MIT
// Yumi Installer: the app on the Home Screen. Pick a decrypted .ipa from Files, tap Installa, read the engine's log.
//
// The app installs nothing itself: it runs as mobile with no sandbox (like OneiOS's other apps) and hands the file to
// yumi-installerd, the root engine, over its UNIX socket (engine.h YI_SOCKET). The engine serves only this app's
// CDHash. The document picker copies the chosen file into the app's temporary folder; the engine reads that copy,
// which is removed when the install ends.
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#include "../engine.h"

// ---- the engine's socket ------------------------------------------------------------------------------------------
// Sends one request line and calls `line` (on the main queue) with every answer line; `end` gets the last one.
static void EngineRequest(NSString *request, void (^line)(NSString *), void (^end)(NSString *last)) {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un addr = { .sun_family = AF_UNIX };
    snprintf(addr.sun_path, sizeof addr.sun_path, "%s", YI_SOCKET);
    if (fd < 0 || connect(fd, (struct sockaddr *)&addr, sizeof addr) != 0) {
      NSString *why = [NSString stringWithFormat:@"refused: il motore non risponde (%s)", strerror(errno)];
      if (fd >= 0) close(fd);
      dispatch_async(dispatch_get_main_queue(), ^{ end(why); });
      return;
    }
    NSString *req = [request stringByAppendingString:@"\n"];
    const char *bytes = req.UTF8String;
    write(fd, bytes, strlen(bytes));
    FILE *f = fdopen(fd, "r");
    char buf[4096];
    NSString *last = @"refused: il motore ha chiuso senza risposta";
    while (f && fgets(buf, sizeof buf, f)) {
      size_t n = strlen(buf);
      if (n && buf[n - 1] == '\n') buf[n - 1] = 0;
      NSString *s = @(buf) ?: @"";
      last = s;
      if ([s hasPrefix:@"done "] || [s hasPrefix:@"refused"] || [s hasPrefix:@"ok "]) break;
      dispatch_async(dispatch_get_main_queue(), ^{ line(s); });
    }
    if (f) fclose(f); else close(fd);
    dispatch_async(dispatch_get_main_queue(), ^{ end(last); });
  });
}

// ---- the screen ---------------------------------------------------------------------------------------------------
@interface InstallerViewController : UIViewController <UIDocumentPickerDelegate>
@end

@implementation InstallerViewController {
  UILabel *_status;
  UILabel *_file;
  UIButton *_pick;
  UIButton *_install;
  UITextView *_log;
  NSURL *_chosen;
  BOOL _busy;
}

static UIButton *MakeButton(NSString *title, UIColor *color) {
  UIButtonConfiguration *c = [UIButtonConfiguration filledButtonConfiguration];
  c.title = title;
  c.baseBackgroundColor = color;
  c.cornerStyle = UIButtonConfigurationCornerStyleLarge;
  c.contentInsets = NSDirectionalEdgeInsetsMake(14, 20, 14, 20);
  UIButton *b = [UIButton buttonWithConfiguration:c primaryAction:nil];
  b.translatesAutoresizingMaskIntoConstraints = NO;
  return b;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.view.backgroundColor = UIColor.systemBackgroundColor;

  UILabel *title = [UILabel new];
  title.text = @"Yumi Installer";
  title.font = [UIFont systemFontOfSize:34 weight:UIFontWeightBold];
  UILabel *sub = [UILabel new];
  sub.text = @"Installa un .ipa decifrato, senza PC.";
  sub.textColor = UIColor.secondaryLabelColor;
  sub.numberOfLines = 0;

  _status = [UILabel new];
  _status.numberOfLines = 0;
  _status.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
  _status.text = @"Controllo il motore…";

  _file = [UILabel new];
  _file.numberOfLines = 0;
  _file.textColor = UIColor.secondaryLabelColor;
  _file.text = @"Nessun file scelto";

  UIColor *pink = [UIColor colorWithRed:0.93 green:0.36 blue:0.62 alpha:1];
  _pick = MakeButton(@"Scegli un file .ipa", pink);
  [_pick addTarget:self action:@selector(pick) forControlEvents:UIControlEventPrimaryActionTriggered];
  _install = MakeButton(@"Installa", UIColor.systemGreenColor);
  [_install addTarget:self action:@selector(install) forControlEvents:UIControlEventPrimaryActionTriggered];
  _install.enabled = NO;

  _log = [UITextView new];
  _log.editable = NO;
  _log.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
  _log.backgroundColor = UIColor.secondarySystemBackgroundColor;
  _log.layer.cornerRadius = 12;
  _log.textContainerInset = UIEdgeInsetsMake(10, 8, 10, 8);
  _log.translatesAutoresizingMaskIntoConstraints = NO;

  UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[ title, sub, _status, _file, _pick, _install ]];
  stack.axis = UILayoutConstraintAxisVertical;
  stack.spacing = 14;
  [stack setCustomSpacing:4 afterView:title];
  [stack setCustomSpacing:22 afterView:sub];
  stack.translatesAutoresizingMaskIntoConstraints = NO;
  [self.view addSubview:stack];
  [self.view addSubview:_log];

  UILayoutGuide *g = self.view.safeAreaLayoutGuide;
  [NSLayoutConstraint activateConstraints:@[
    [stack.topAnchor constraintEqualToAnchor:g.topAnchor constant:24],
    [stack.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
    [stack.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-20],
    [_log.topAnchor constraintEqualToAnchor:stack.bottomAnchor constant:20],
    [_log.leadingAnchor constraintEqualToAnchor:stack.leadingAnchor],
    [_log.trailingAnchor constraintEqualToAnchor:stack.trailingAnchor],
    [_log.bottomAnchor constraintEqualToAnchor:g.bottomAnchor constant:-16],
  ]];

  EngineRequest(@"ping", ^(NSString *l) {}, ^(NSString *last) {
    self->_status.text = [last hasPrefix:@"ok "] ? @"Motore pronto." : [NSString stringWithFormat:@"Motore non disponibile: %@", last];
    self->_status.textColor = [last hasPrefix:@"ok "] ? UIColor.labelColor : UIColor.systemRedColor;
  });
}

- (void)append:(NSString *)line {
  _log.text = _log.text.length ? [_log.text stringByAppendingFormat:@"\n%@", line] : line;
  [_log scrollRangeToVisible:NSMakeRange(_log.text.length, 0)];
}

- (void)pick {
  if (_busy) return;
  UTType *ipa = [UTType typeWithFilenameExtension:@"ipa"] ?: UTTypeData;
  UIDocumentPickerViewController *p = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[ ipa, UTTypeZIP, UTTypeData ]
                                                                                                  asCopy:YES];
  p.delegate = self;
  p.allowsMultipleSelection = NO;
  [self presentViewController:p animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
  NSURL *u = urls.firstObject;
  if (!u) return;
  if (![u.pathExtension.lowercaseString isEqualToString:@"ipa"]) {
    _file.text = [NSString stringWithFormat:@"%@ non è un .ipa", u.lastPathComponent];
    [[NSFileManager defaultManager] removeItemAtURL:u error:nil];
    return;
  }
  if (_chosen) [[NSFileManager defaultManager] removeItemAtURL:_chosen error:nil];
  _chosen = u;
  NSNumber *size = nil;
  [u getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
  _file.text = [NSString stringWithFormat:@"%@ (%.1f MB)", u.lastPathComponent, size.doubleValue / 1e6];
  _install.enabled = YES;
}

- (void)install {
  if (!_chosen || _busy) return;
  _busy = YES;
  _install.enabled = NO;
  _pick.enabled = NO;
  _log.text = @"";
  _status.textColor = UIColor.labelColor;
  _status.text = @"Installo…";
  NSURL *file = _chosen;
  EngineRequest([@"install " stringByAppendingString:file.path], ^(NSString *l) { [self append:l]; }, ^(NSString *last) {
    self->_busy = NO;
    self->_pick.enabled = YES;
    [[NSFileManager defaultManager] removeItemAtURL:file error:nil];
    self->_chosen = nil;
    self->_file.text = @"Nessun file scelto";
    if ([last isEqualToString:@"done 0"]) {
      self->_status.textColor = UIColor.systemGreenColor;
      self->_status.text = @"Installata. Riavvia iOS per usarla: comparirà sulla Home.";
    } else if ([last isEqualToString:@"done 2"]) {
      self->_status.textColor = UIColor.systemRedColor;
      self->_status.text = @"Rifiutata: l'.ipa è cifrato (serve una versione decifrata).";
    } else {
      self->_status.textColor = UIColor.systemRedColor;
      self->_status.text = [NSString stringWithFormat:@"Non installata (%@). Il log qui sotto dice perché.", last];
    }
  });
}
@end

// ---- app and scene ------------------------------------------------------------------------------------------------
@interface SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@end
@implementation SceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
  self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
  self.window.rootViewController = [[InstallerViewController alloc] init];
  [self.window makeKeyAndVisible];
}
@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
  return YES;
}
- (UISceneConfiguration *)application:(UIApplication *)application
    configurationForConnectingSceneSession:(UISceneSession *)session
                                   options:(UISceneConnectionOptions *)options {
  UISceneConfiguration *c = [[UISceneConfiguration alloc] initWithName:@"Default" sessionRole:session.role];
  c.delegateClass = [SceneDelegate class];
  return c;
}
@end

int main(int argc, char *argv[]) {
  @autoreleasepool {
    return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
  }
}
