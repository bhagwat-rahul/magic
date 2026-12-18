/* Tk owns the window and event loop. Metal owns the layout and highlights. */
#define Point QuickDrawPoint
#define Rect QuickDrawRect
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CATransaction.h>
#undef Rect
#undef Point
#undef ABS
#include <tkMacOSX.h>
#include "utils/magic.h"
#include "utils/geometry.h"
#include "windows/windows.h"
#include "graphics/graphics.h"
#include "graphics/grTkInt.h"
#include "graphics/grMetal.h"
#include "database/fonts.h"

static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static id<MTLRenderPipelineState> paint, blend, composite, glyphPaint;

typedef struct {
    id<MTLBuffer> edges;
    uint32_t start[96];
} FontEdges;
static FontEdges *fonts;
static int fontCount;
static id<MTLBuffer> patterns;
static int patternCount, stipple, lineStyle;
static uint32_t pixel = 0xff000000;

/* Keep these layouts in sync with grMetal.h. */
typedef struct {
    int16_t x, y, right, bottom;
    uint32_t style;
} ScreenPrimitive;
typedef struct {
    uint32_t color;
    uint16_t pattern, kind;
    int16_t thirdX, thirdY;
} ScreenStyle;
_Static_assert(sizeof(ScreenPrimitive) == 12 && sizeof(ScreenStyle) == 12,
               "Metal screen stride");

/* Primitives grow forward and styles backward in shared Metal storage.
 * Start small; larger batches amortize dense layout draws. */
#define SMALL_BATCH (48 * 1024)
#define LARGE_BATCH (1024 * 1024)
typedef struct Batch {
    struct Batch *next;
    id<MTLBuffer> buffer;
    id<MTLCommandBuffer> reader;
    unsigned char *data;
    size_t count, styleIndex;
} Batch;
typedef struct {
    Batch *first, *last;
    size_t count;
} BatchList;

typedef struct {
    CAMetalLayer *layer;
    id<MTLTexture> layout, overlay, temporary;
    id<MTLCommandBuffer> commands, previous;
    dispatch_source_t display;
    Tcl_TimerToken pending;
    Pixmap scratch;
    CGRect dirty;
    bool highlighting;
#ifdef TouchpadScrollMask
    int scroll[2];
    unsigned int scrollState;
#endif
    BatchList stream, small, large;
} Canvas;

static id<MTLRenderPipelineState>
pipeline(id<MTLLibrary> lib, NSString *vertex, NSString *fragment, bool alpha)
{
    MTLRenderPipelineDescriptor *desc = [[MTLRenderPipelineDescriptor alloc] init];
    desc.vertexFunction = [[lib newFunctionWithName:vertex] autorelease];
    desc.fragmentFunction = [[lib newFunctionWithName:fragment] autorelease];
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    if (alpha)
    {
	desc.colorAttachments[0].blendingEnabled = YES;
	desc.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
	desc.colorAttachments[0].destinationAlphaBlendFactor =
	        MTLBlendFactorOneMinusSourceAlpha;
    }
    NSError *error = nil;
    id<MTLRenderPipelineState> result = [device newRenderPipelineStateWithDescriptor:desc
                                                                               error:&error];
    if (!result) NSLog(@"Magic Metal pipeline %@: %@", vertex, error);
    [desc release];
    return result;
}

void
grAquaShutdown(void)
{
    for (int i = 0; i < fontCount; i++)
	[fonts[i].edges release];
    free(fonts);
    fonts = NULL;
    fontCount = 0;
    [glyphPaint release];
    glyphPaint = nil;
    [paint release];
    paint = nil;
    [blend release];
    blend = nil;
    [patterns release];
    patterns = nil;
    [composite release];
    composite = nil;
    [queue release];
    queue = nil;
    [device release];
    device = nil;
}

bool
grAquaInit(void)
{
    if (device) return TRUE;
    device = MTLCreateSystemDefaultDevice();
    queue = [device newCommandQueue];
    NSError *error = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:shaderSource options:nil error:&error];
    if (lib)
    {
	paint = pipeline(lib, @"geometry", @"paint", FALSE);
	blend = pipeline(lib, @"geometry", @"paint", TRUE);
	glyphPaint = pipeline(lib, @"glyphVertex", @"glyphPaint", FALSE);
	composite = pipeline(lib, @"screen", @"composite", FALSE);
	[lib release];
    }
    if (!queue || !paint || !blend || !composite || !glyphPaint)
    {
	NSLog(@"Magic Aqua requires Metal: %@", error);
	grAquaShutdown();
	return FALSE;
    }
    grAquaSetPatterns(NULL, 1);
    return TRUE;
}

static id<MTLTexture>
texture(int width, int height)
{
    MTLTextureDescriptor *desc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                               width:width
                                                              height:height
                                                           mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return [device newTextureWithDescriptor:desc];
}

static id<MTLRenderCommandEncoder>
encoder(id<MTLCommandBuffer> commands, id<MTLTexture> target, MTLLoadAction load)
{
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = load;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    return [commands renderCommandEncoderWithDescriptor:pass];
}

static void present(ClientData data);

static void
schedule(Canvas *c)
{
    if (!c->commands) c->commands = [[queue commandBuffer] retain];
    if (!c->pending) c->pending = Tcl_CreateTimerHandler(0, present, (ClientData)c);
}

static void
draw(Canvas *c)
{
    Point size = {c->layout.width, c->layout.height};
    id<MTLRenderCommandEncoder> e =
            encoder(c->commands, c->highlighting ? c->overlay : c->layout, MTLLoadActionLoad);
    /* Only screen-space layout batches contain antialiased Tk text. The
     * highlight layer must allow transparent rectangles to erase pixels. */
    [e setRenderPipelineState:c->highlighting ? paint : blend];
    [e setVertexBytes:&size length:sizeof(size) atIndex:1];
    [e setFragmentBuffer:patterns offset:0 atIndex:0];
    for (Batch *b = c->stream.first; b; b = b->next)
    {
	b->reader = [c->commands retain];
	[e setVertexBuffer:b->buffer offset:0 atIndex:0];
	[e setVertexBuffer:b->buffer offset:0 atIndex:2];
	[e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4
	    instanceCount:b->count];
    }
    [e endEncoding];
}

static void
pushBatch(BatchList *list, Batch *b)
{
    b->next = NULL;
    if (list->last) list->last->next = b;
    else list->first = b;
    list->last = b;
    list->count++;
}

/* Pass no canvas at teardown. Metal retains submitted buffers until done. */
static void
clearBatches(BatchList *list, Canvas *c)
{
    for (Batch *b = list->first; b;)
    {
	Batch *next = b->next;
	/* Short flushes are frequent. Bound the two pools to 4.5 and 32 MiB. */
	bool small = b->buffer.length == SMALL_BATCH;
	BatchList *pool = c ? (small ? &c->small : &c->large) : NULL;
	if (pool && pool->count < (small ? 96 : 32))
	    pushBatch(pool, b);
	else
	{
	    [b->reader release];
	    [b->buffer release];
	    free(b);
	}
	b = next;
    }
    *list = (BatchList){0};
}

static __attribute__((cold)) Batch *
nextBatch(Canvas *c)
{
    if (!c->commands) schedule(c);
    BatchList *pool = c->stream.first ? &c->large : &c->small;
    size_t bytes = c->stream.first ? LARGE_BATCH : SMALL_BATCH;
    Batch *b = pool->first;
    if (b && b->reader.status >= MTLCommandBufferStatusCompleted)
    {
	pool->first = b->next;
	if (!pool->first) pool->last = NULL;
	pool->count--;
	[b->reader release];
	b->reader = nil;
    }
    else
    {
	b = calloc(1, sizeof(*b));
	if (!b) Tcl_Panic("Magic: out of memory for Metal batch");
	b->buffer = [device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
	if (!b->buffer) Tcl_Panic("Magic: cannot allocate Metal geometry buffer");
	b->data = b->buffer.contents;
    }
    b->count = 0;
    b->styleIndex = bytes / sizeof(ScreenStyle);
    pushBatch(&c->stream, b);
    return b;
}

/* Reserve room for both records, but share consecutive identical styles. */
static inline void
appendScreen(Canvas *c, ScreenPrimitive p, ScreenStyle style)
{
    Batch *b = c->stream.last;
    if (!b || b->count + 2 > b->styleIndex) b = nextBatch(c);
    ScreenStyle *styles = (ScreenStyle *)b->data;
    if (!b->count || memcmp(&style, &styles[b->styleIndex], sizeof(style)))
	styles[--b->styleIndex] = style;
    p.style = b->styleIndex;
    ((ScreenPrimitive *)b->data)[b->count++] = p;
}

/* Tk fonts and glyphs require a Tk drawable. Consume only the marked area
 * as horizontal runs before the next geometry batch, preserving draw order. */
static void
collectText(Canvas *c)
{
    if (CGRectIsEmpty(c->dirty)) return;
    CGContextRef ctx = Tk_MacOSXGetCGContextForDrawable(c->scratch);
    size_t stride = CGBitmapContextGetBytesPerRow(ctx) / 4;
    uint32_t *data = CGBitmapContextGetData(ctx);
    int right = CGRectGetMaxX(c->dirty), bottom = CGRectGetMaxY(c->dirty);
    for (int y = c->dirty.origin.y; y < bottom; y++)
    {
	uint32_t *row = data + y * stride;
	for (int x = c->dirty.origin.x; x < right;)
	{
	    if (!row[x])
	    {
		x++;
		continue;
	    }
	    int left = x;
	    uint32_t color = row[x];
	    do
	    {
		row[x++] = 0;
	    } while (x < right && row[x] == color);
	    appendScreen(c, (ScreenPrimitive){left, y, x - 1, y}, (ScreenStyle){color});
	}
    }
    c->dirty = CGRectNull;
}

static void
flush(Canvas *c)
{
    collectText(c);
    if (!c->stream.first) return;
    draw(c);
    clearBatches(&c->stream, c);
}

static void
startPresenter(Canvas *c)
{
    CAMetalLayer *layer = c->layer;
    id<MTLTexture> layout = c->layout, overlay = c->overlay;
    id<MTLCommandQueue> commands = queue;
    id<MTLRenderPipelineState> pipeline = composite;
    c->display = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_OR, 0, 0,
            dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    dispatch_source_set_event_handler(c->display, ^{
	@autoreleasepool
	{
	    id<CAMetalDrawable> drawable = [layer nextDrawable];
	    if (!drawable || drawable.texture.width != layout.width ||
		    drawable.texture.height != layout.height) return;
	    id<MTLCommandBuffer> frame = [commands commandBuffer];
	    id<MTLRenderCommandEncoder> e =
	            encoder(frame, drawable.texture, MTLLoadActionDontCare);
	    [e setRenderPipelineState:pipeline];
	    [e setFragmentTexture:layout atIndex:0];
	    [e setFragmentTexture:overlay atIndex:1];
	    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	    [e endEncoding];
	    [frame presentDrawable:drawable];
	    [frame commit];
	}
    });
    dispatch_resume(c->display);
}

static void
present(ClientData data)
{
    Canvas *c = (Canvas *)data;
    c->pending = NULL;
    @autoreleasepool
    {
	flush(c);
	[c->commands commit];
	if (!c->layer.hidden) dispatch_source_merge_data(c->display, 1);

	/* Bound GPU work, not display refresh. Never discard incremental draws. */
	if (c->previous && c->previous.status < MTLCommandBufferStatusCompleted)
	    [c->previous waitUntilCompleted];
	[c->previous release];
	c->previous = c->commands;
	c->commands = nil;
    }
}

#if TK_MAJOR_VERSION >= 9
/* Borrow the swatch's BGRA pixels directly. Tk 9's XGetImage converts
 * them to RGBA, but Aqua's XPutImage expects the original byte order. */
XImage
grAquaLayerImage(Pixmap pixmap)
{
    CGContextRef ctx = Tk_MacOSXGetCGContextForDrawable(pixmap);
    return (XImage){.format = ZPixmap,
                    .bits_per_pixel = 32,
                    .width = CGBitmapContextGetWidth(ctx),
                    .height = CGBitmapContextGetHeight(ctx),
                    .bytes_per_line = CGBitmapContextGetBytesPerRow(ctx),
                    .data = CGBitmapContextGetData(ctx)};
}
#endif

bool
grAquaCanvasFits(MagWindow *w, int width, int height)
{
    Canvas *c = (Canvas *)w->w_grdata2;
    return c && c->layout.width == width && c->layout.height == height;
}

void
grAquaPosition(MagWindow *w)
{
    Tk_Window win = (Tk_Window)w->w_grdata;
    Canvas *c = (Canvas *)w->w_grdata2;
    if (!c) return;
    NSWindow *window = Tk_MacOSXGetNSWindowForDrawable(Tk_WindowId(win));
    CALayer *parent = window.contentView.layer;
    Tk_Window top = win;
    while (!Tk_IsTopLevel(top))
	top = Tk_Parent(top);
    int x, y, tx, ty;
    Tk_GetRootCoords(win, &x, &y);
    Tk_GetRootCoords(top, &tx, &ty);
    CGRect frame = CGRectMake(x - tx, y - ty, c->layout.width, c->layout.height);
    if (!parent.geometryFlipped)
	frame.origin.y = parent.bounds.size.height - CGRectGetMaxY(frame);
    if (c->layer.superlayer == parent && CGRectEqualToRect(c->layer.frame, frame) &&
        c->layer.hidden == !Tk_IsMapped(win))
	return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (c->layer.superlayer != parent) [parent addSublayer:c->layer];
    c->layer.frame = frame;
    c->layer.drawableSize = frame.size;
    c->layer.hidden = !Tk_IsMapped(win);
    [CATransaction commit];
    if (!c->layer.hidden) schedule(c);
}

void
grAquaLock(MagWindow *w)
{
    Canvas *c = (Canvas *)w->w_grdata2;
    if (!c)
    {
	Tk_Window win = grCurrent.window;
	int width = Tk_Width(win), height = Tk_Height(win);
	c = calloc(1, sizeof(*c));
	if (!c) Tcl_Panic("Magic: out of memory for Metal canvas");
	c->layer = [[CAMetalLayer alloc] init];
	c->layer.device = device;
	c->layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
	c->layer.magnificationFilter = kCAFilterNearest;
	c->layout = texture(width, height);
	c->overlay = texture(width, height);
	startPresenter(c);
	c->scratch = Tk_GetPixmap(grXdpy, Tk_WindowId(win), width, height, Tk_Depth(win));
	CGContextClearRect(Tk_MacOSXGetCGContextForDrawable(c->scratch),
	                   CGRectMake(0, 0, width, height));
	c->dirty = CGRectNull;
	w->w_grdata2 = (ClientData)c;
	schedule(c);
	[encoder(c->commands, c->layout, MTLLoadActionClear) endEncoding];
	[encoder(c->commands, c->overlay, MTLLoadActionClear) endEncoding];
	grAquaPosition(w);
    }
    if (c->highlighting) flush(c);
    c->highlighting = FALSE;
    grCurrent.windowid = c->scratch;
}

void
grAquaFree(MagWindow *w)
{
    Canvas *c = (Canvas *)w->w_grdata2;
    if (!c) return;
    if (c->pending) Tcl_DeleteTimerHandler(c->pending);
    [c->previous release];
    [c->layer removeFromSuperlayer];
    [c->layer release];
    [c->commands release];
    [c->layout release];
    [c->overlay release];
    [c->temporary release];
    clearBatches(&c->stream, NULL);
    clearBatches(&c->small, NULL);
    clearBatches(&c->large, NULL);
    Tk_FreePixmap(grXdpy, c->scratch);
    dispatch_source_cancel(c->display);
    dispatch_release(c->display);
    free(c);
    w->w_grdata2 = NULL;
}

#ifdef TouchpadScrollMask
/* Tk packs signed pixel deltas into the high (X) and low (Y) halves.
 * Queue wheel steps so user macros run after we finish using the canvas. */
void
grAquaScroll(MagWindow *w, XEvent *event)
{
    Canvas *c = (Canvas *)w->w_grdata2;
    if (!c) return;
    XEvent wheel = *event;
    unsigned int delta = event->xkey.keycode;
    const int step = 40;
    if (c->scrollState != event->xkey.state)
    {
	c->scrollState = event->xkey.state;
	c->scroll[0] = c->scroll[1] = 0;
    }
    wheel.type = MouseWheelEvent;
    for (int axis = 0; axis < 2; axis++, delta >>= 16)
    {
	if (axis) wheel.xkey.state |= ShiftMask;
	c->scroll[axis] += (int16_t)delta;
	while (abs(c->scroll[axis]) >= step)
	{
	    int direction = c->scroll[axis] > 0 ? 1 : -1;
	    c->scroll[axis] -= direction * step;
	    wheel.xkey.keycode = direction * 120;
	    Tk_QueueWindowEvent(&wheel, TCL_QUEUE_TAIL);
	}
    }
}
#endif

static Canvas *
currentCanvas(void)
{
    if (!grCurrent.window || !grCurrent.mw) return NULL;
    Canvas *c = (Canvas *)grCurrent.mw->w_grdata2;
    return c && grCurrent.windowid == c->scratch ? c : NULL;
}

void
grAquaDamage(int x, int y, int width, int height)
{
    Canvas *c = currentCanvas();
    if (!c) return;
    schedule(c);
    CGRect bounds = CGRectMake(0, 0, c->layout.width, c->layout.height);
    c->dirty =
            CGRectUnion(c->dirty, CGRectIntersection(bounds, CGRectMake(x, y, width, height)));
}

void
grAquaHighlights(MagWindow *w)
{
    if (w->w_flags & WIND_OFFSCREEN) return;
    Canvas *c = (Canvas *)w->w_grdata2;
    flush(c);
    c->highlighting = TRUE;
}

void
grAquaClearHighlights(MagWindow *w, int x, int y, int width, int height)
{
    Canvas *c = (Canvas *)w->w_grdata2;
    if (!c || width <= 0 || height <= 0) return;
    schedule(c);
    if (!c->highlighting)
	flush(c);
    else
	collectText(c);
    appendScreen(c, (ScreenPrimitive){x, y, x + width - 1, y + height - 1}, (ScreenStyle){0});
    if (!c->highlighting)
    {
	c->highlighting = TRUE;
	flush(c);
	c->highlighting = FALSE;
    }
}

void
grAquaCopy(MagWindow *w, int x, int y, int width, int height, int dx, int dy)
{
    Canvas *c = (Canvas *)w->w_grdata2;
    if (!c) return;
    int left = MAX(0, -MIN(x, dx)), top = MAX(0, -MIN(y, dy));
    width = MIN(width, (int)c->layout.width - MAX(x, dx)) - left;
    height = MIN(height, (int)c->layout.height - MAX(y, dy)) - top;
    if (width <= 0 || height <= 0) return;
    schedule(c);
    flush(c);
    if (!c->temporary) c->temporary = texture(c->layout.width, c->layout.height);
    id<MTLBlitCommandEncoder> blit = [c->commands blitCommandEncoder];
    MTLSize size = MTLSizeMake(width, height, 1);
    MTLOrigin zero = MTLOriginMake(0, 0, 0);
    [blit copyFromTexture:c->layout
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(x + left, y + top, 0)
                   sourceSize:size
                    toTexture:c->temporary
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:zero];
    [blit copyFromTexture:c->temporary
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:zero
                   sourceSize:size
                    toTexture:c->layout
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(dx + left, dy + top, 0)];
    [blit endEncoding];
}

int
grAquaReadPixel(MagWindow *w, int x, int y)
{
    Canvas *c = (Canvas *)w->w_grdata2;
    if (!c || x < 0 || y < 0 || x >= c->layout.width || y >= c->layout.height) return 0;
    schedule(c);
    flush(c);
    id<MTLBuffer> result = [device newBufferWithLength:256
                                               options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> blit = [c->commands blitCommandEncoder];
    [blit copyFromTexture:c->layout
                         sourceSlice:0
                         sourceLevel:0
                        sourceOrigin:MTLOriginMake(x, y, 0)
                          sourceSize:MTLSizeMake(1, 1, 1)
                            toBuffer:result
                   destinationOffset:0
              destinationBytesPerRow:256
            destinationBytesPerImage:256];
    [blit endEncoding];
    [c->commands commit];
    [c->commands waitUntilCompleted];
    [c->commands release];
    c->commands = [[queue commandBuffer] retain];
    int color = *(uint32_t *)result.contents & 0xffffff;
    [result release];
    return color;
}

void
grAquaSetPatterns(int **table, int n)
{
    [patterns release];
    patternCount = n;
    stipple = 0;
    patterns = [device newBufferWithLength:MAX(n, 1) * 8 options:MTLResourceStorageModeShared];
    unsigned char *rows = patterns.contents;
    for (int i = 1; i < n; i++)
	for (int j = 0; j < 8; j++)
	    rows[i * 8 + j] = table[i][j];
}

void
grAquaSetStipple(int index)
{
    stipple = (index > 0 && index < patternCount) ? index : 0;
}

void
grAquaSetColor(int rgb)
{
    pixel = 0xff000000u | rgb;
}

void
grtkSetLineStyle(int style)
{
    lineStyle = style & 255;
}

static inline void
screenPrimitive(Canvas *c, ScreenPrimitive p, ScreenStyle style)
{
    if (c->dirty.size.width > 0) collectText(c);
    appendScreen(c, p, style);
}

void
grtkFillRect(Rect *r)
{
    Canvas *c = currentCanvas();
    int top = grMagicToX(r->r_ytop), bottom = grMagicToX(r->r_ybot);
    if (c)
    {
	screenPrimitive(c, (ScreenPrimitive){r->r_xbot, top, r->r_xtop, bottom},
	                (ScreenStyle){pixel, stipple});
	return;
    }
    /* The Tk layer palette draws into small offscreen pixmaps. */
    CGContextRef ctx = Tk_MacOSXGetCGContextForDrawable(grCurrent.windowid);
    if (!ctx) return;
    int width = CGBitmapContextGetWidth(ctx), height = CGBitmapContextGetHeight(ctx);
    size_t stride = CGBitmapContextGetBytesPerRow(ctx) / 4;
    uint32_t *pixels = CGBitmapContextGetData(ctx);
    unsigned char *rows = patterns.contents;
    for (int y = MAX(0, top); y <= MIN(height - 1, bottom); y++)
	for (int x = MAX(0, r->r_xbot); x <= MIN(width - 1, r->r_xtop); x++)
	    if (!stipple || (rows[8 * stipple + (y & 7)] & (1 << (x & 7))))
		pixels[y * stride + x] = pixel;
}

static CGContextRef
textContext(void)
{
    CGContextRef ctx = Tk_MacOSXGetCGContextForDrawable(grCurrent.windowid);
    if (!ctx) return NULL;
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 0, CGBitmapContextGetHeight(ctx));
    CGContextScaleCTM(ctx, 1, -1);
    CGContextSetShouldAntialias(ctx, false);
    CGContextSetRGBFillColor(ctx, ((pixel >> 16) & 255) / 255., ((pixel >> 8) & 255) / 255.,
                             (pixel & 255) / 255., 1);
    return ctx;
}

void
grtkFillPolygon(Point *p, int n)
{
    if (n < 3) return;
    Canvas *c = currentCanvas();
    if (c)
    {
	/* GrClipTriangle returns a convex polygon. */
	for (int i = 2; i < n; i++)
	    screenPrimitive(c,
	                    (ScreenPrimitive){p[0].p_x, grMagicToX(p[0].p_y), p[i - 1].p_x,
	                                      grMagicToX(p[i - 1].p_y)},
	                    (ScreenStyle){pixel, stipple, 2, p[i].p_x, grMagicToX(p[i].p_y)});
	return;
    }
    CGContextRef ctx = textContext();
    if (!ctx) return;
    CGContextMoveToPoint(ctx, p[0].p_x, grMagicToX(p[0].p_y));
    for (int i = 1; i < n; i++)
	CGContextAddLineToPoint(ctx, p[i].p_x, grMagicToX(p[i].p_y));
    CGContextFillPath(ctx);
    CGContextRestoreGState(ctx);
}

void
grtkDrawLine(int x1, int y1, int x2, int y2)
{
    Canvas *c = currentCanvas();
    y1 = grMagicToX(y1);
    y2 = grMagicToX(y2);
    if (c)
    {
	screenPrimitive(c, (ScreenPrimitive){x1, y1, x2, y2},
	                (ScreenStyle){pixel, lineStyle, 1});
	return;
    }
    CGContextRef ctx = textContext();
    if (!ctx) return;
    CGContextSetRGBStrokeColor(ctx, ((pixel >> 16) & 255) / 255., ((pixel >> 8) & 255) / 255.,
                               (pixel & 255) / 255., 1);
    CGContextSetLineCap(ctx, kCGLineCapSquare);
    CGContextMoveToPoint(ctx, x1 + .5, y1 + .5);
    CGContextAddLineToPoint(ctx, x2 + .5, y2 + .5);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
}

/* Magic appends immutable fonts. Pack all contours of a font once, with
 * each non-horizontal edge ordered by y for the shader's crossing test. */
static FontEdges *
fontEdges(int font)
{
    if (font >= fontCount)
    {
	FontEdges *next = calloc(DBNumFonts, sizeof(FontEdges));
	if (!next) Tcl_Panic("Magic: out of memory for Metal font cache");
	if (fontCount) memcpy(next, fonts, fontCount * sizeof(FontEdges));
	free(fonts);
	fonts = next;
	fontCount = DBNumFonts;
    }
    FontEdges *cache = &fonts[font];
    if (cache->edges) return cache;
    NSMutableData *data = [[NSMutableData alloc] init];
    for (int i = 0; i < 95; i++)
    {
	for (FontChar *path = DBFontList[font]->mf_vectors[i]; path; path = path->fc_next)
	{
	    if (path->fc_numpoints < 3) continue;
	    Point *p = path->fc_points;
	    for (int j = 0, k = path->fc_numpoints - 1; j < path->fc_numpoints; k = j++)
	    {
		Point a = p[k], b = p[j];
		if (a.p_y == b.p_y) continue;
		if (a.p_y > b.p_y)
		{
		    a = p[j];
		    b = p[k];
		}
		float slope = (float)(b.p_x - a.p_x) / (b.p_y - a.p_y);
		float edge[] = {a.p_x, a.p_y, slope, b.p_y};
		[data appendBytes:edge length:sizeof(edge)];
	    }
	}
	cache->start[i + 1] = data.length / (4 * sizeof(float));
    }
    if (data.length)
	cache->edges = [device newBufferWithBytes:data.bytes
	                                   length:data.length
	                                  options:MTLResourceStorageModeShared];
    [data release];
    return cache;
}

static inline int
glyphIndex(unsigned char ch)
{
    return (ch >= 32 && ch <= 126 ? ch : '?') - 32;
}

void
grtkFontText(char *text, int font, int size, int rotate, Point *pos, Rect *clip,
             LinkedRect *obscure)
{
    MagicFont *f = DBFontList[font];
    int bottom = 0, height = f->mf_extents.r_ytop;
    for (char *p = text; *p; p++)
    {
	Rect box = f->mf_bbox[glyphIndex(*p)];
	bottom = MIN(bottom, box.r_ybot);
	height = MAX(height, box.r_ytop);
    }
    if (height <= 0 || size <= 0) return;
    Canvas *canvas = currentCanvas();
    FontEdges *cache = canvas && !obscure ? fontEdges(font) : NULL;
    if (cache && cache->edges)
    {
	int width = canvas->layout.width, rows = canvas->layout.height;
	int x = MAX(0, clip->r_xbot), y = MAX(0, grMagicToX(clip->r_ytop));
	int right = MIN(width, clip->r_xtop + 1), end = MIN(rows, grMagicToX(clip->r_ybot) + 1);
	if (x >= right || y >= end) return;
	schedule(canvas);
	flush(canvas);
	id<MTLRenderCommandEncoder> e = encoder(
	        canvas->commands, canvas->highlighting ? canvas->overlay : canvas->layout,
	        MTLLoadActionLoad);
	[e setScissorRect:(MTLScissorRect){x, y, right - x, end - y}];
	[e setRenderPipelineState:glyphPaint];
	double angle = -rotate * M_PI / 180, scale = (double)size / height;
	double dx = scale * cos(angle), dy = scale * sin(angle);
	double ox = pos->p_x - bottom * dy, oy = grMagicToX(pos->p_y) + bottom * dx;
	for (; *text; text++)
	{
	    int i = glyphIndex(*text);
	    Rect r = f->mf_bbox[i];
	    struct {
		float bounds[4], origin[2], axis[2], viewport[2];
		uint32_t color, count;
	    } g = {{r.r_xbot, r.r_ybot, r.r_xtop, r.r_ytop},
	           {ox, oy},
	           {dx, dy},
	           {width, rows},
	           pixel,
	           cache->start[i + 1] - cache->start[i]};
	    if (g.count)
	    {
		[e setVertexBytes:&g length:sizeof(g) atIndex:0];
		[e setFragmentBytes:&g length:sizeof(g) atIndex:0];
		[e setFragmentBuffer:cache->edges
		              offset:cache->start[i] * 4 * sizeof(float)
		             atIndex:1];
		[e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
	    }
	    Point step = f->mf_offset[i];
	    ox += dx * step.p_x + dy * step.p_y;
	    oy += dy * step.p_x - dx * step.p_y;
	}
	[e endEncoding];
	return;
    }

    /* Non-layout pixmaps and complex obscuring regions use the Tk bitmap. */
    CGContextRef ctx = textContext();
    if (!ctx) return;
    CGContextClipToRect(ctx, CGRectMake(clip->r_xbot, grMagicToX(clip->r_ytop),
                                        clip->r_xtop - clip->r_xbot + 1,
                                        clip->r_ytop - clip->r_ybot + 1));
    for (; obscure; obscure = obscure->r_next)
    {
	Rect *r = &obscure->r_r;
	CGContextAddRect(ctx, CGContextGetClipBoundingBox(ctx));
	CGContextAddRect(ctx, CGRectMake(r->r_xbot, grMagicToX(r->r_ytop),
	                                 r->r_xtop - r->r_xbot + 1, r->r_ytop - r->r_ybot + 1));
	CGContextEOClip(ctx);
    }
    CGContextTranslateCTM(ctx, pos->p_x, grMagicToX(pos->p_y));
    CGContextRotateCTM(ctx, -rotate * M_PI / 180);
    CGContextScaleCTM(ctx, (double)size / height, -(double)size / height);
    CGContextTranslateCTM(ctx, 0, -bottom);
    for (; *text; text++)
    {
	int i = glyphIndex(*text);
	for (FontChar *c = f->mf_vectors[i]; c; c = c->fc_next)
	{
	    Point *p = c->fc_points;
	    if (c->fc_numpoints < 3) continue;
	    CGContextMoveToPoint(ctx, p->p_x, p->p_y);
	    for (int j = 1; j < c->fc_numpoints; j++)
		CGContextAddLineToPoint(ctx, p[j].p_x, p[j].p_y);
	    CGContextClosePath(ctx);
	}
	CGRect bounds = CGRectIntersection(CGContextGetPathBoundingBox(ctx),
	                                   CGContextGetClipBoundingBox(ctx));
	if (!CGRectIsEmpty(bounds))
	{
	    bounds = CGRectIntegral(
	            CGRectInset(CGContextConvertRectToDeviceSpace(ctx, bounds), -1, -1));
	    grAquaDamage(bounds.origin.x, bounds.origin.y, bounds.size.width,
	                 bounds.size.height);
	}
	CGContextEOFillPath(ctx);
	CGContextTranslateCTM(ctx, f->mf_offset[i].p_x, f->mf_offset[i].p_y);
    }
    CGContextRestoreGState(ctx);
}
