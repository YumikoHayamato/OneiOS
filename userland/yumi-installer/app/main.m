// SPDX-License-Identifier: MIT
// Yumi Installer: the app on the Home Screen. Pick a decrypted .ipa from Files, tap Installa; see the installed apps,
// the space they take, and remove them.
//
// The app installs nothing itself: it runs as mobile with no sandbox (like OneiOS's other apps) and hands the file to
// yumi-installerd, the root engine, over its UNIX socket (engine.h YI_SOCKET). The engine serves only this app's
// CDHash. The document picker copies the chosen file into the app's temporary folder; the engine reads that copy,
// which is removed when the install ends.
//
// Look: Liquid Glass (UIGlassEffect, iOS 26+) over a pink-violet gradient; a blur on an older system.
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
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

static NSString *Bytes(unsigned long long b) {
  return [NSByteCountFormatter stringFromByteCount:(long long)b countStyle:NSByteCountFormatterCountStyleFile];
}

// ---- glass --------------------------------------------------------------------------------------------------------
static UIVisualEffectView *Glass(CGFloat radius) {
  UIVisualEffect *effect = nil;
  if (@available(iOS 26.0, *)) {
    UIGlassEffect *g = [UIGlassEffect effectWithStyle:UIGlassEffectStyleRegular];
    g.interactive = YES;
    effect = g;
  } else {
    effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial];
  }
  UIVisualEffectView *v = [[UIVisualEffectView alloc] initWithEffect:effect];
  v.translatesAutoresizingMaskIntoConstraints = NO;
  v.layer.cornerRadius = radius;
  v.layer.cornerCurve = kCACornerCurveContinuous;
  v.clipsToBounds = YES;
  return v;
}

static UIButton *GlassButton(NSString *title, NSString *symbol, BOOL prominent, UIColor *tint) {
  UIButtonConfiguration *c = nil;
  if (@available(iOS 26.0, *)) {
    c = prominent ? [UIButtonConfiguration prominentGlassButtonConfiguration] : [UIButtonConfiguration glassButtonConfiguration];
  } else {
    c = prominent ? [UIButtonConfiguration filledButtonConfiguration] : [UIButtonConfiguration tintedButtonConfiguration];
    c.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
  }
  c.title = title;
  if (symbol) { c.image = [UIImage systemImageNamed:symbol]; c.imagePadding = 8; }
  c.contentInsets = NSDirectionalEdgeInsetsMake(14, 22, 14, 22);
  c.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *in) {
    NSMutableDictionary *d = [in mutableCopy];
    d[NSFontAttributeName] = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    return d;
  };
  UIButton *b = [UIButton buttonWithConfiguration:c primaryAction:nil];
  if (tint) b.tintColor = tint;
  b.translatesAutoresizingMaskIntoConstraints = NO;
  return b;
}

static UILabel *Label(CGFloat size, UIFontWeight weight, UIColor *color) {
  UILabel *l = [UILabel new];
  l.font = [UIFont systemFontOfSize:size weight:weight];
  l.textColor = color;
  l.numberOfLines = 0;
  return l;
}

// The icon SpringBoard shows (a private class method of UIImage, looked up by name), else a symbol.
static UIImage *AppIcon(NSString *bundleID) {
  SEL sel = NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:format:scale:");
  if ([UIImage respondsToSelector:sel]) {
    UIImage *(*fn)(id, SEL, NSString *, int, CGFloat) = (void *)[UIImage methodForSelector:sel];
    CGFloat scale = UITraitCollection.currentTraitCollection.displayScale;  // UIScreen.mainScreen: deprecated in iOS 26
    UIImage *img = fn([UIImage class], sel, bundleID, 2, scale > 0 ? scale : 3.0);
    if (img) return img;
  }
  return [UIImage systemImageNamed:@"app.dashed"];
}

// ---- the screen ---------------------------------------------------------------------------------------------------
@interface InstallerViewController : UIViewController <UIDocumentPickerDelegate>
@end

@implementation InstallerViewController {
  CAGradientLayer *_gradient;
  UIStackView *_stack;
  UILabel *_status;
  UIImageView *_statusDot;
  UILabel *_file;
  UIButton *_pick;
  UIButton *_install;
  UIProgressView *_progress;
  UILabel *_step;
  UIButton *_logToggle;
  UITextView *_log;
  UILabel *_appsTitle;
  UIStackView *_apps;
  NSURL *_chosen;
  BOOL _busy;
  NSUInteger _signed;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  _gradient = [CAGradientLayer layer];
  _gradient.colors = @[ (id)[UIColor colorWithRed:0.98 green:0.47 blue:0.71 alpha:1].CGColor,
                        (id)[UIColor colorWithRed:0.62 green:0.36 blue:0.93 alpha:1].CGColor,
                        (id)[UIColor colorWithRed:0.25 green:0.30 blue:0.80 alpha:1].CGColor ];
  _gradient.startPoint = CGPointMake(0, 0);
  _gradient.endPoint = CGPointMake(1, 1);
  [self.view.layer insertSublayer:_gradient atIndex:0];

  UIScrollView *scroll = [UIScrollView new];
  scroll.translatesAutoresizingMaskIntoConstraints = NO;
  scroll.alwaysBounceVertical = YES;
  [self.view addSubview:scroll];

  _stack = [UIStackView new];
  _stack.axis = UILayoutConstraintAxisVertical;
  _stack.spacing = 16;
  _stack.translatesAutoresizingMaskIntoConstraints = NO;
  [scroll addSubview:_stack];

  UILayoutGuide *g = self.view.safeAreaLayoutGuide;
  [NSLayoutConstraint activateConstraints:@[
    [scroll.topAnchor constraintEqualToAnchor:self.view.topAnchor],
    [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
    [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    [_stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:12],
    [_stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-24],
    [_stack.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:18],
    [_stack.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-18],
  ]];

  // header
  UILabel *title = Label(36, UIFontWeightHeavy, UIColor.whiteColor);
  title.text = @"Yumi Installer";
  UILabel *sub = Label(16, UIFontWeightMedium, [UIColor colorWithWhite:1 alpha:0.85]);
  sub.text = @"Le tue app, installate da un .ipa. Senza PC.";
  [_stack addArrangedSubview:title];
  [_stack setCustomSpacing:2 afterView:title];
  [_stack addArrangedSubview:sub];

  // status pill
  UIVisualEffectView *pill = Glass(20);
  _statusDot = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"circle.fill"]];
  _statusDot.tintColor = UIColor.systemYellowColor;
  _statusDot.preferredSymbolConfiguration = [UIImageSymbolConfiguration configurationWithPointSize:10];
  _status = Label(15, UIFontWeightSemibold, UIColor.labelColor);
  _status.text = @"Controllo il motore…";
  UIStackView *pillRow = [[UIStackView alloc] initWithArrangedSubviews:@[ _statusDot, _status ]];
  pillRow.spacing = 8;
  pillRow.alignment = UIStackViewAlignmentCenter;
  pillRow.translatesAutoresizingMaskIntoConstraints = NO;
  [pill.contentView addSubview:pillRow];
  [self pin:pillRow in:pill.contentView inset:UIEdgeInsetsMake(10, 14, 10, 14)];
  [_stack addArrangedSubview:pill];

  // install card
  UIVisualEffectView *card = Glass(28);
  UILabel *cardTitle = Label(22, UIFontWeightBold, UIColor.labelColor);
  cardTitle.text = @"Installa un'app";
  _file = Label(15, UIFontWeightRegular, UIColor.secondaryLabelColor);
  _file.text = @"Scegli un .ipa decifrato da File (i download di Safari sono lì).";
  _pick = GlassButton(@"Scegli un file .ipa", @"doc.badge.plus", NO, nil);
  [_pick addTarget:self action:@selector(pick) forControlEvents:UIControlEventPrimaryActionTriggered];
  _install = GlassButton(@"Installa", @"arrow.down.app.fill", YES, [UIColor colorWithRed:0.93 green:0.30 blue:0.60 alpha:1]);
  [_install addTarget:self action:@selector(install) forControlEvents:UIControlEventPrimaryActionTriggered];
  _install.hidden = YES;
  _progress = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
  _progress.hidden = YES;
  _step = Label(13, UIFontWeightMedium, UIColor.secondaryLabelColor);
  _step.hidden = YES;
  UIStackView *cardStack = [[UIStackView alloc] initWithArrangedSubviews:@[ cardTitle, _file, _pick, _install, _progress, _step ]];
  cardStack.axis = UILayoutConstraintAxisVertical;
  cardStack.spacing = 12;
  cardStack.translatesAutoresizingMaskIntoConstraints = NO;
  [card.contentView addSubview:cardStack];
  [self pin:cardStack in:card.contentView inset:UIEdgeInsetsMake(20, 20, 20, 20)];
  [_stack addArrangedSubview:card];

  // installed apps
  _appsTitle = Label(20, UIFontWeightBold, UIColor.whiteColor);
  _appsTitle.text = @"App installate";
  [_stack setCustomSpacing:26 afterView:card];
  [_stack addArrangedSubview:_appsTitle];
  _apps = [UIStackView new];
  _apps.axis = UILayoutConstraintAxisVertical;
  _apps.spacing = 10;
  [_stack addArrangedSubview:_apps];

  // log (folded)
  _logToggle = GlassButton(@"Mostra il log", @"text.alignleft", NO, nil);
  [_logToggle addTarget:self action:@selector(toggleLog) forControlEvents:UIControlEventPrimaryActionTriggered];
  [_stack setCustomSpacing:26 afterView:_apps];
  [_stack addArrangedSubview:_logToggle];
  _log = [UITextView new];
  _log.editable = NO;
  _log.scrollEnabled = NO;
  _log.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
  _log.backgroundColor = [UIColor colorWithWhite:0 alpha:0.35];
  _log.textColor = UIColor.whiteColor;
  _log.layer.cornerRadius = 16;
  _log.textContainerInset = UIEdgeInsetsMake(12, 10, 12, 10);
  _log.hidden = YES;
  [_stack addArrangedSubview:_log];

  [self ping];
  [self reloadApps];
}

- (void)viewDidLayoutSubviews {
  [super viewDidLayoutSubviews];
  _gradient.frame = self.view.bounds;
}

- (UIStatusBarStyle)preferredStatusBarStyle {
  return UIStatusBarStyleLightContent;
}

- (void)pin:(UIView *)v in:(UIView *)box inset:(UIEdgeInsets)i {
  [NSLayoutConstraint activateConstraints:@[
    [v.topAnchor constraintEqualToAnchor:box.topAnchor constant:i.top],
    [v.bottomAnchor constraintEqualToAnchor:box.bottomAnchor constant:-i.bottom],
    [v.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:i.left],
    [v.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-i.right],
  ]];
}

- (void)setStatus:(NSString *)text color:(UIColor *)color {
  _status.text = text;
  _statusDot.tintColor = color;
}

- (void)ping {
  EngineRequest(@"ping", ^(NSString *l) {}, ^(NSString *last) {
    if ([last hasPrefix:@"ok "]) [self setStatus:@"Motore pronto" color:UIColor.systemGreenColor];
    else [self setStatus:[NSString stringWithFormat:@"Motore non disponibile: %@", last] color:UIColor.systemRedColor];
  });
}

- (void)append:(NSString *)line {
  _log.text = _log.text.length ? [_log.text stringByAppendingFormat:@"\n%@", line] : line;
}

- (void)toggleLog {
  _log.hidden = !_log.hidden;
  UIButtonConfiguration *c = _logToggle.configuration;
  c.title = _log.hidden ? @"Mostra il log" : @"Nascondi il log";
  _logToggle.configuration = c;
}

// ---- installed apps -----------------------------------------------------------------------------------------------
- (void)reloadApps {
  NSMutableArray<NSArray<NSString *> *> *rows = [NSMutableArray array];
  EngineRequest(@"list", ^(NSString *l) {
    NSArray *f = [l componentsSeparatedByString:@"\t"];
    if (f.count >= 6 && [f[0] isEqualToString:@"app"]) [rows addObject:f];
  }, ^(NSString *last) {
    for (UIView *v in self->_apps.arrangedSubviews) [v removeFromSuperview];
    unsigned long long total = 0;
    for (NSArray<NSString *> *r in rows) {
      unsigned long long b = strtoull(r[4].UTF8String, NULL, 10);
      total += b;
      [self->_apps addArrangedSubview:[self rowFor:r[1] name:r[2] version:r[3] bytes:b]];
    }
    if (rows.count == 0) {
      UILabel *none = Label(15, UIFontWeightMedium, [UIColor colorWithWhite:1 alpha:0.8]);
      none.text = [last hasPrefix:@"done"] ? @"Ancora nessuna. Le app che installi compaiono qui." : @"Elenco non disponibile.";
      [self->_apps addArrangedSubview:none];
      self->_appsTitle.text = @"App installate";
    } else {
      self->_appsTitle.text = [NSString stringWithFormat:@"App installate · %lu · %@", (unsigned long)rows.count, Bytes(total)];
    }
  });
}

- (UIView *)rowFor:(NSString *)bundleID name:(NSString *)name version:(NSString *)version bytes:(unsigned long long)bytes {
  UIVisualEffectView *row = Glass(22);
  UIImageView *icon = [[UIImageView alloc] initWithImage:AppIcon(bundleID)];
  icon.translatesAutoresizingMaskIntoConstraints = NO;
  icon.contentMode = UIViewContentModeScaleAspectFit;
  icon.layer.cornerRadius = 12;
  icon.layer.cornerCurve = kCACornerCurveContinuous;
  icon.clipsToBounds = YES;
  [icon.widthAnchor constraintEqualToConstant:52].active = YES;
  [icon.heightAnchor constraintEqualToConstant:52].active = YES;
  UILabel *n = Label(17, UIFontWeightSemibold, UIColor.labelColor);
  n.text = name;
  UILabel *d = Label(13, UIFontWeightRegular, UIColor.secondaryLabelColor);
  d.text = [NSString stringWithFormat:@"Versione %@ · %@", version, bytes ? Bytes(bytes) : @"non trovata"];
  UIStackView *texts = [[UIStackView alloc] initWithArrangedSubviews:@[ n, d ]];
  texts.axis = UILayoutConstraintAxisVertical;
  texts.spacing = 2;
  UIButton *del = [UIButton systemButtonWithImage:[UIImage systemImageNamed:@"trash"] target:nil action:nil];
  del.tintColor = UIColor.systemRedColor;
  [del addAction:[UIAction actionWithHandler:^(__kindof UIAction *a) { [self confirmUninstall:bundleID name:name]; }]
      forControlEvents:UIControlEventPrimaryActionTriggered];
  UIStackView *line = [[UIStackView alloc] initWithArrangedSubviews:@[ icon, texts, del ]];
  line.spacing = 14;
  line.alignment = UIStackViewAlignmentCenter;
  line.translatesAutoresizingMaskIntoConstraints = NO;
  [row.contentView addSubview:line];
  [self pin:line in:row.contentView inset:UIEdgeInsetsMake(12, 12, 12, 14)];
  return row;
}

- (void)confirmUninstall:(NSString *)bundleID name:(NSString *)name {
  if (_busy) return;
  UIAlertController *a = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Disinstallare %@?", name]
                                                              message:@"L'app e i suoi file vengono tolti da questo iPhone."
                                                       preferredStyle:UIAlertControllerStyleAlert];
  [a addAction:[UIAlertAction actionWithTitle:@"Annulla" style:UIAlertActionStyleCancel handler:nil]];
  [a addAction:[UIAlertAction actionWithTitle:@"Disinstalla" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
    self->_busy = YES;
    [self setStatus:[NSString stringWithFormat:@"Disinstallo %@…", name] color:UIColor.systemOrangeColor];
    EngineRequest([@"uninstall " stringByAppendingString:bundleID], ^(NSString *l) { [self append:l]; }, ^(NSString *last) {
      self->_busy = NO;
      if ([last isEqualToString:@"done 0"]) [self setStatus:[NSString stringWithFormat:@"%@ disinstallata", name] color:UIColor.systemGreenColor];
      else [self setStatus:[NSString stringWithFormat:@"Non disinstallata (%@)", last] color:UIColor.systemRedColor];
      [self reloadApps];
    });
  }]];
  [self presentViewController:a animated:YES completion:nil];
}

// ---- install ------------------------------------------------------------------------------------------------------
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
  _file.text = [NSString stringWithFormat:@"%@ · %@", u.lastPathComponent, Bytes(size.unsignedLongLongValue)];
  _file.textColor = UIColor.labelColor;
  [UIView animateWithDuration:0.25 animations:^{ self->_install.hidden = NO; }];
}

- (void)setStep:(NSString *)text progress:(float)p {
  _step.text = text;
  [_progress setProgress:p animated:YES];
}

- (void)install {
  if (!_chosen || _busy) return;
  _busy = YES;
  _signed = 0;
  _install.enabled = NO;
  _pick.enabled = NO;
  _log.text = @"";
  _progress.hidden = NO;
  _step.hidden = NO;
  [self setStep:@"Apro l'.ipa…" progress:0.05];
  [self setStatus:@"Installo…" color:UIColor.systemOrangeColor];
  NSURL *file = _chosen;
  EngineRequest([@"install " stringByAppendingString:file.path], ^(NSString *l) {
    [self append:l];
    if ([l hasPrefix:@"unzipping"]) [self setStep:@"Estraggo i file…" progress:0.15];
    else if ([l hasPrefix:@"app "]) [self setStep:@"Firmo i programmi…" progress:0.3];
    else if ([l hasPrefix:@"signed "]) {
      self->_signed++;
      [self setStep:[NSString stringWithFormat:@"Firmati %lu programmi…", (unsigned long)self->_signed]
           progress:MIN(0.7f, 0.3f + 0.08f * (float)self->_signed)];
    }
    else if ([l hasPrefix:@"placed "]) [self setStep:@"Metto l'app al suo posto…" progress:0.75];
    else if ([l hasPrefix:@"trusted now"]) [self setStep:@"Il sistema si fida dell'app…" progress:0.85];
    else if ([l hasPrefix:@"registering"]) [self setStep:@"La aggiungo alla Home…" progress:0.92];
  }, ^(NSString *last) {
    self->_busy = NO;
    self->_pick.enabled = YES;
    self->_install.enabled = YES;
    self->_install.hidden = YES;
    [[NSFileManager defaultManager] removeItemAtURL:file error:nil];
    self->_chosen = nil;
    self->_file.text = @"Scegli un .ipa decifrato da File (i download di Safari sono lì).";
    self->_file.textColor = UIColor.secondaryLabelColor;
    BOOL ready = [self->_log.text containsString:@"status: ready"];
    if ([last isEqualToString:@"done 0"]) {
      [self setStep:ready ? @"Fatto: è già sulla Home." : @"Fatto: comparirà dopo il prossimo riavvio di iOS." progress:1];
      [self setStatus:ready ? @"Installata" : @"Installata · serve un riavvio" color:UIColor.systemGreenColor];
    } else if ([last isEqualToString:@"done 2"]) {
      [self setStep:@"Questo .ipa è cifrato: serve una versione decifrata." progress:0];
      [self setStatus:@"Rifiutata" color:UIColor.systemRedColor];
    } else if ([last isEqualToString:@"done 3"]) {
      [self setStep:@"Questo .ipa usa un nome riservato a OneiOS." progress:0];
      [self setStatus:@"Rifiutata" color:UIColor.systemRedColor];
    } else {
      [self setStep:@"Non installata: apri il log qui sotto per il motivo." progress:0];
      [self setStatus:[NSString stringWithFormat:@"Errore (%@)", last] color:UIColor.systemRedColor];
    }
    [self reloadApps];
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
