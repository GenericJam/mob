// MobNode.m — Mob UI tree node implementation.

#import "MobNode.h"
#import <math.h>

@implementation MobAccessibilityAction
@end

@implementation MobNode

- (instancetype)init {
    if ((self = [super init])) {
        _textSize = 14.0;
        _maxLines = 0;
        _padding = 0.0;
        _paddingTop = -1.0;
        _paddingRight = -1.0;
        _paddingBottom = -1.0;
        _paddingLeft = -1.0;
        _fontWeight = @"regular";
        _textAlign = @"left";
        _italic = NO;
        _lineHeight = 0.0;
        _letterSpacing = 0.0;
        _thickness = 1.0;
        _fixedSize = 0.0;
        _value = NAN; // NaN = indeterminate (progress) or not-yet-set (slider)
        _minValue = 0.0;
        _maxValue = 1.0;
        _checked = NO;
        _axis = @"vertical";
        _showIndicator = YES;
        _rowAlign = @"center";
        _gap = 0.0;
        _wrapSpacing = 0.0;
        _wrapRunSpacing = 0.0;
        _boxAlign = @"top_leading";
        _offsetX = 0.0;
        _anchoredEdgePadding = 8.0;
        _anchoredFlip = YES;
        _anchoredClamp = YES;
        _arrangementStyle = @"automatic";
        _offsetY = 0.0;
        _clipWidth = 1.0;
        _clipHeight = 1.0;
        _keyboardTypeStr = @"default";
        _returnKeyStr = @"done";
        _textContentTypeStr = @""; // empty = no hint (default UITextContentType behaviour)
        _contentModeStr = @"fit";
        _imageGrayscale = NO;
        _zoomable = NO;
        _maxZoom = 4.0;
        _doubleTapZoom = 2.5;
        _fixedWidth = 0.0;
        _fixedHeight = 0.0;
        _layoutWeight = 0.0;
        _fillWidth = NO;
        _fillWidthSet = NO;
        _lazyContent = NO;
        _scrollAnchorBottom = NO;
        _respectFold = YES;
        _cornerRadius = 0.0;
        _nativeViewHandle = -1;     // -1 = no native component slot assigned (MOB-100)
        _sheetCornerRadius = -1.0;  // -1 = unset — use the system default sheet corner radius
        _dragIndicatorWidth = -1.0; // -1 = no custom indicator supplied — use system default
        _dragIndicatorHeight = -1.0;
        _dragIndicatorRailHeight = -1.0;
        _videoAutoplay = NO;
        _videoLoop = NO;
        _videoControls = YES;
        _children = [NSMutableArray array];
        _accessibilityActions = @[];
    }
    return self;
}

@end
