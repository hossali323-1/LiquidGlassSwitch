#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreImage/CoreImage.h>
#import <objc/runtime.h>

static const NSInteger kLGTag = 0x4C47;
static char kLGSetupKey, kLGGlassKey, kLGLinkKey, kLGUntilKey, kLGPendingKey;

// ===== Tunables =====
static const CGFloat kLGRefraction = 0.65;  // how hard the rim bends light (fraction of radius)
static const CGFloat kLGPrism      = 0.30;  // chromatic split (prism / rainbow edge)
static const CGFloat kLGMagnify    = 0.88;  // < 1 magnifies the center like a lens
static const CGFloat kLGPressScale = 1.45;  // bubble size while pressed

#pragma mark - GPU shader (refraction + distortion + prism)

static NSString *const kLGKernelSrc =
@"kernel vec4 liquidGlass(sampler src, vec2 c, vec2 hs, float strength, float prism, float mag) {"
"  vec2 p = destCoord() - c;"
"  float rad = hs.y;"
"  vec2 q = abs(p) - vec2(max(hs.x - rad, 0.0), 0.0);"
"  vec2 qc = max(q, vec2(0.0));"
"  float sd = length(qc) - rad;"
"  float edge = 1.0 - clamp(-sd / (rad * 0.9), 0.0, 1.0);"
"  float bend = edge * edge * edge;"
"  vec2 nRound = normalize(sign(p) * qc + vec2(0.0001));"
"  vec2 nFlat = vec2(0.0, sign(p.y));"
"  vec2 n = mix(nFlat, nRound, step(0.0, q.x));"
"  vec2 base = c + p * mix(mag, 1.0, edge);"
"  vec2 off = n * bend * strength;"
"  float r = sample(src, samplerTransform(src, base + off * (1.0 + prism))).r;"
"  vec4 g = sample(src, samplerTransform(src, base + off));"
"  float b = sample(src, samplerTransform(src, base + off * (1.0 - prism))).b;"
"  vec4 col = vec4(r, g.g, b, g.a);"
"  float light = clamp(dot(n, vec2(-0.45, 0.9)), 0.0, 1.0);"
"  float rim = smoothstep(0.7, 1.0, edge) * (0.12 + 0.45 * light);"
"  col.rgb = min(col.rgb + vec3(rim + 0.03) * col.a, vec3(col.a));"
"  return col;"
"}";

static CIKernel *LGKernel(void) {
    static CIKernel *k; static dispatch_once_t once;
    dispatch_once(&once, ^{ k = [CIKernel kernelWithString:kLGKernelSrc]; });
    return k;
}

static CIContext *LGContext(void) {
    static CIContext *c; static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [CIContext contextWithOptions:@{kCIContextUseSoftwareRenderer: @NO}]; });
    return c;
}

#pragma mark - Glass view

@interface LGGlassView : UIView
@property (nonatomic, strong) UIImageView *lens;      // refracted image goes here
@property (nonatomic, strong) CAGradientLayer *shine; // specular highlight
@end

@implementation LGGlassView
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.tag = kLGTag;
        self.userInteractionEnabled = NO;
        self.backgroundColor = [UIColor clearColor];
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

        _lens = [[UIImageView alloc] initWithFrame:self.bounds];
        _lens.clipsToBounds = YES;
        _lens.contentMode = UIViewContentModeScaleToFill;
        [self addSubview:_lens];

        _shine = [CAGradientLayer layer];
        _shine.colors = @[(id)[UIColor colorWithWhite:1 alpha:0.55].CGColor,
                          (id)[UIColor colorWithWhite:1 alpha:0.0].CGColor];
        _shine.startPoint = CGPointMake(0.5, 0.0);
        _shine.endPoint   = CGPointMake(0.5, 1.0);
        [self.layer addSublayer:_shine];

        self.layer.borderWidth = 0.6;
        self.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.6].CGColor;
        self.layer.shadowColor = [UIColor blackColor].CGColor;
        self.layer.shadowOpacity = 0.18;
        self.layer.shadowRadius = 5.0;
        self.layer.shadowOffset = CGSizeMake(0, 2);
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    CGFloat r = MIN(b.size.width, b.size.height) / 2.0;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.layer.cornerRadius = r;
    _lens.frame = b;
    _lens.layer.cornerRadius = r;
    CGRect s = CGRectMake(b.size.width * 0.16, 1.5, b.size.width * 0.68, b.size.height * 0.42);
    _shine.frame = s;
    _shine.cornerRadius = s.size.height / 2.0;
    self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:b cornerRadius:r].CGPath;
    [CATransaction commit];
}
@end

#pragma mark - Helpers

@interface UISwitch (LiquidGlass)
- (void)lg_applyGlass;
- (void)lg_render;
- (void)lg_scheduleRender;
- (void)lg_runFor:(double)seconds;
- (void)lg_pressDown;
- (void)lg_pressUp;
- (void)lg_valueChanged;
@end

// Drives the per-frame refraction only while the switch is moving
@interface LGLinkProxy : NSObject
@property (nonatomic, weak) UISwitch *sw;
- (void)tick:(CADisplayLink *)link;
@end

@implementation LGLinkProxy
- (void)tick:(CADisplayLink *)link {
    UISwitch *sw = self.sw;
    NSNumber *until = sw ? objc_getAssociatedObject(sw, &kLGUntilKey) : nil;
    if (!sw || !sw.window || CACurrentMediaTime() > until.doubleValue) {
        [link invalidate];
        if (sw) {
            objc_setAssociatedObject(sw, &kLGLinkKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [sw lg_render];
        }
        return;
    }
    [sw lg_render];
}
@end

// The knob: biggest near-square subview a bit smaller than the switch
static UIView *LGFindKnob(UIView *root, CGFloat switchH) {
    UIView *best = nil;
    for (UIView *v in root.subviews) {
        if (v.tag == kLGTag) continue;
        CGSize s = v.bounds.size;
        BOOL looksLikeKnob = s.height > switchH * 0.6 && s.height <= switchH * 0.95 &&
                             s.width >= s.height * 0.9 && s.width <= s.height * 1.5;
        if (looksLikeKnob && (!best || s.height > best.bounds.size.height)) best = v;
        UIView *deep = LGFindKnob(v, switchH);
        if (deep && (!best || deep.bounds.size.height > best.bounds.size.height)) best = deep;
    }
    return best;
}

// Removes the stock white knob so only the glass remains
static void LGStrip(UIView *v) {
    if (v.tag == kLGTag) return;
    if ([v isKindOfClass:[UIImageView class]]) ((UIImageView *)v).image = nil;
    v.backgroundColor = [UIColor clearColor];
    v.layer.shadowOpacity = 0;
    for (UIView *sub in v.subviews) LGStrip(sub);
}

// Color behind the switch (cell background) so the lens never samples "nothing"
static UIColor *LGBackdropColor(UIView *v) {
    for (UIView *s = v.superview; s; s = s.superview) {
        if (s.backgroundColor && CGColorGetAlpha(s.backgroundColor.CGColor) > 0.9) return s.backgroundColor;
    }
    return [UIColor whiteColor];
}

#pragma mark - Hooks

%hook UISwitch

- (void)layoutSubviews {
    %orig;
    [self lg_applyGlass];
    [self lg_scheduleRender];
}

- (void)didMoveToWindow {
    %orig;
    if (self.window && !objc_getAssociatedObject(self, &kLGSetupKey)) {
        objc_setAssociatedObject(self, &kLGSetupKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [self addTarget:self action:@selector(lg_pressDown) forControlEvents:UIControlEventTouchDown];
        [self addTarget:self action:@selector(lg_pressUp)
       forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        [self addTarget:self action:@selector(lg_valueChanged) forControlEvents:UIControlEventValueChanged];
    }
    if (self.window) [self lg_scheduleRender];
}

- (void)setOn:(BOOL)on animated:(BOOL)animated {
    %orig;
    if (animated) [self lg_runFor:0.6];
    else [self lg_scheduleRender];
}

%new
- (void)lg_applyGlass {
    UIView *knob = LGFindKnob(self, self.bounds.size.height);
    if (!knob) return;
    LGStrip(knob);
    if (![knob viewWithTag:kLGTag]) {
        LGGlassView *glass = [[LGGlassView alloc] initWithFrame:knob.bounds];
        [knob addSubview:glass];
        objc_setAssociatedObject(self, &kLGGlassKey, glass, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

%new
- (void)lg_scheduleRender {
    if (objc_getAssociatedObject(self, &kLGPendingKey)) return;
    objc_setAssociatedObject(self, &kLGPendingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    dispatch_async(dispatch_get_main_queue(), ^{
        objc_setAssociatedObject(self, &kLGPendingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [self lg_render];
    });
}

// Snapshot what is behind the knob, bend it on the GPU, show it inside the glass
%new
- (void)lg_render {
    LGGlassView *glass = objc_getAssociatedObject(self, &kLGGlassKey);
    UIView *target = self.superview ?: self;
    if (!glass || !glass.window || !LGKernel()) return;

    CALayer *gp = glass.layer.presentationLayer ?: glass.layer;
    CALayer *tp = target.layer.presentationLayer ?: target.layer;
    CGRect r = [gp convertRect:gp.bounds toLayer:tp];
    if (r.size.width < 2 || r.size.height < 2) return;

    CGFloat m = ceil(r.size.height * 0.5);           // margin so the rim can pull from outside
    CGFloat s = [UIScreen mainScreen].scale;
    CGSize cap = CGSizeMake(r.size.width + 2 * m, r.size.height + 2 * m);

    glass.hidden = YES;
    UIGraphicsBeginImageContextWithOptions(cap, YES, s);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    [LGBackdropColor(self) setFill];
    UIRectFill(CGRectMake(0, 0, cap.width, cap.height));
    CGContextTranslateCTM(ctx, -(r.origin.x - m), -(r.origin.y - m));
    [target.layer renderInContext:ctx];
    UIImage *snap = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    glass.hidden = NO;
    if (!snap.CGImage) return;

    CIImage *input = [CIImage imageWithCGImage:snap.CGImage];
    CGFloat mp = m * s;
    CGRect outRect = CGRectMake(mp, mp, r.size.width * s, r.size.height * s);
    CGFloat hw = outRect.size.width / 2.0, hh = outRect.size.height / 2.0;

    CIImage *output = [LGKernel() applyWithExtent:outRect
                                      roiCallback:^CGRect(int index, CGRect rect) { return CGRectInset(rect, -mp, -mp); }
                                        arguments:@[input,
                                                    [CIVector vectorWithX:CGRectGetMidX(outRect) Y:CGRectGetMidY(outRect)],
                                                    [CIVector vectorWithX:hw Y:hh],
                                                    @(hh * kLGRefraction), @(kLGPrism), @(kLGMagnify)]];
    if (!output) return;
    CGImageRef cg = [LGContext() createCGImage:output fromRect:outRect];
    if (cg) {
        glass.lens.image = [UIImage imageWithCGImage:cg scale:s orientation:UIImageOrientationUp];
        CGImageRelease(cg);
    }
}

%new
- (void)lg_runFor:(double)seconds {
    objc_setAssociatedObject(self, &kLGUntilKey, @(CACurrentMediaTime() + seconds), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!objc_getAssociatedObject(self, &kLGLinkKey)) {
        LGLinkProxy *proxy = [LGLinkProxy new];
        proxy.sw = self;
        CADisplayLink *link = [CADisplayLink displayLinkWithTarget:proxy selector:@selector(tick:)];
        [link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        objc_setAssociatedObject(self, &kLGLinkKey, link, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

// Press: knob swells into a glass bubble
%new
- (void)lg_pressDown {
    UIView *g = objc_getAssociatedObject(self, &kLGGlassKey);
    [self lg_runFor:30.0];
    [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.55 initialSpringVelocity:0.8
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{ g.transform = CGAffineTransformMakeScale(kLGPressScale, kLGPressScale * 0.92); }
                     completion:nil];
}

// Release: jelly wobble back
%new
- (void)lg_pressUp {
    UIView *g = objc_getAssociatedObject(self, &kLGGlassKey);
    [self lg_runFor:1.0];
    [UIView animateWithDuration:0.55 delay:0 usingSpringWithDamping:0.4 initialSpringVelocity:1.2
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{ g.transform = CGAffineTransformIdentity; }
                     completion:nil];
}

%new
- (void)lg_valueChanged {
    [self lg_runFor:0.8];
}

%end
