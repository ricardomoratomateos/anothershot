// Contract between Blood (domain + application) and macOS (this shim).
// Rules: no business logic here. The shim never decides what is a secret.
// All calls happen on the main thread. Text is UTF-8. Image pixels are straight RGBA8,
// tightly packed, top-left origin. Slices are passed as (pointer, size_t).
#ifndef BLOODSHOT_MAC_H
#define BLOODSHOT_MAC_H

#include <stddef.h>
#include <stdint.h>

typedef struct { double x, y, w, h; } BsRect;

// Events returned by bs_next_event.
enum { BS_EVENT_CAPTURE = 1, BS_EVENT_QUIT = 2, BS_EVENT_CAPTURE_WINDOW = 3, BS_EVENT_CAPTURE_SCREEN = 4,
       BS_EVENT_CAPTURE_SCROLL = 5 };
// What the user did in the review window. Up to PIN they are final; the others keep it open.
enum {
    BS_PREVIEW_DISCARD = 0,
    BS_PREVIEW_COPY = 1,
    BS_PREVIEW_SAVE = 2,
    BS_PREVIEW_COPY_TEXT = 3,
    BS_PREVIEW_PIN = 4,
    BS_PREVIEW_MARK = 5,
    BS_PREVIEW_UNDO = 6,
    BS_PREVIEW_EDIT = 7,   // replaces annotation `index` with the mark
    BS_PREVIEW_DELETE = 8  // removes annotation `index`
};
enum { BS_TOOL_HIDE = 0, BS_TOOL_ARROW = 1, BS_TOOL_BOX = 2, BS_TOOL_STEP = 3, BS_TOOL_TEXT = 4 };

// A cover or an annotation, in image pixels. A click has both ends in the same place.
typedef struct {
    double from_x, from_y, to_x, to_y;
    double scale;       // relative to the stroke
    int32_t tool;
    uint32_t number;    // steps only
    uint32_t rgb;       // 0xRRGGBB
    int32_t filled;     // text on a solid label
    uint32_t index;     // EDIT and DELETE only
    uint32_t text_len;  // text only: its share of the text passed next to the marks
} BsMark;

// Menu bar app (accessory policy), status item with "Capture area", "Capture window",
// "Capture screen", "Capture scrolling area", "Open at login" (only inside an app bundle) and
// "Quit". Global hotkeys: Option+Shift+4 area, Option+Shift+5 window, Option+Shift+3 screen,
// Option+Shift+6 scrolling area. Returns 1 on success, 0 if any hotkey is taken (the menu still works).
int32_t bs_app_init(void);
// Pumps the AppKit run loop until something happens. Blocks without busy-waiting.
int32_t bs_next_event(void);

// Screen Recording permission. request shows the system prompt.
int32_t bs_screen_access_granted(void);
int32_t bs_screen_access_request(void);
void bs_screen_access_open_settings(void);

// Dimmed crosshair overlay on every display. 1 = selected, 0 = cancelled (Esc or empty drag).
// out is in global display points, top-left origin (CoreGraphics space).
int32_t bs_select_region(BsRect *out);

// Highlights the window under the pointer; click picks it. 1 = selected, 0 = cancelled (Esc).
// Skips the desktop, the Dock, the menu bar and Bloodshot's own windows.
int32_t bs_select_window(uint32_t *out_window_id);

// Image handles. 0 = failure. Every non-zero handle must be freed once.
uint64_t bs_capture_region(const BsRect *region);
// The window alone, even if other windows cover it, without its shadow.
uint64_t bs_capture_window(uint32_t window_id);
// The whole display that contains the pointer.
uint64_t bs_capture_screen(void);
// The desktop picture of the display that contains the pointer, scaled to width x height.
uint64_t bs_capture_wallpaper(uint32_t width, uint32_t height);
// Scrolling capture, one at a time. begin outlines the area (as bs_select_region returns it) and
// gives the focus back to the app below. 1 = ok. Enter or the shortcut = done, Esc = cancel.
enum { BS_SCROLL_GO_ON = 0, BS_SCROLL_DONE = 1, BS_SCROLL_CANCELLED = 2 };
int32_t bs_scroll_begin(const BsRect *region);
// The area now, without Bloodshot's own windows. An image handle.
uint64_t bs_scroll_capture(void);
// Shows progress and handles pending events without blocking. Returns a BS_SCROLL_*.
int32_t bs_scroll_poll(uint32_t rows, int32_t lost);
void bs_scroll_end(void);
uint32_t bs_image_width(uint64_t image);
uint32_t bs_image_height(uint64_t image);
// Returns bytes written (w*h*4), or 0 if out is too small.
uint64_t bs_image_copy_rgba(uint64_t image, uint8_t *out, size_t out_len);
void bs_image_free(uint64_t image);

// On-device OCR (Vision, accurate, language correction OFF). 0 = failure.
uint64_t bs_ocr_run(const uint8_t *rgba, size_t len, uint32_t width, uint32_t height);
uint32_t bs_ocr_line_count(uint64_t ocr);
// Returns the full UTF-8 byte length; copies only when it fits in out.
uint64_t bs_ocr_line_copy(uint64_t ocr, uint32_t line, uint8_t *out, size_t out_len);
// Bounding box, in image pixels, of the UTF-8 byte range [start, end) of a line. 1 = ok.
int32_t bs_ocr_range_rect(uint64_t ocr, uint32_t line, uint64_t start, uint64_t end, BsRect *out);
void bs_ocr_free(uint64_t ocr);

// What the review window offers behind the capture: `count` RGBA images of width x height, one
// after another in `rgba`. margin and radius are capture pixels.
typedef struct {
    uint32_t width, height, count, margin;
    double radius;
} BsBackdrops;

// Review window, one at a time: open, wait (and update) until a final decision, close.
// `after` slides over `before` at each mark (image pixels) when it opens. 1 = ok.
// Enter/Cmd+C = copy, Cmd+S = save, Cmd+T = copy text, Cmd+P = pin, Esc = discard.
// H, A, R, N and T pick a tool, Cmd+Z = undo, Delete = remove the selected annotation. `stroke` is the line width in image pixels.
// Swatches or the arrow keys change the backdrop: an index, or -1 for none.
int32_t bs_review_open(const uint8_t *before, size_t before_len, const uint8_t *after, size_t after_len,
                       uint32_t width, uint32_t height, const BsRect *marks, size_t mark_count,
                       const uint8_t *backdrop_rgba, size_t backdrop_len, const BsBackdrops *backdrops,
                       int32_t backdrop, double stroke);
// Blocks until the user does something. *mark is set on MARK, EDIT and DELETE.
int32_t bs_review_wait(BsMark *mark);
// The text of the last MARK or EDIT, in UTF-8. Returns the full length; copies only when it fits.
uint64_t bs_review_text(uint8_t *out, size_t out_len);
// `after` has no annotations: they are `marks`, whose texts follow one another in `text`.
int32_t bs_review_update(const uint8_t *after, size_t after_len, uint32_t width, uint32_t height,
                         uint32_t hidden_count, const BsMark *marks, size_t mark_count,
                         const uint8_t *text, size_t text_len);
// Draws annotations into the image, exactly as the review shows them. 1 = ok.
int32_t bs_draw_marks(uint8_t *rgba, size_t len, uint32_t width, uint32_t height, const BsMark *marks,
                      size_t mark_count, const uint8_t *text, size_t text_len, double stroke);
// Returns the backdrop in use.
int32_t bs_review_close(void);

// Keeps the image floating above other windows. Drag to move, double-click or Esc to close. 1 = ok.
int32_t bs_pin_image(const uint8_t *rgba, size_t len, uint32_t width, uint32_t height);

// Normal windows in every Space, without ours: "id\tvisible (0/1)\tapp\ttitle\n" in UTF-8.
// Returns the full byte length; copies only when it fits in out.
uint64_t bs_window_list(uint8_t *out, size_t out_len);
// Shows a short notice that fades out by itself, even if the caller never pumps events again.
enum { BS_NOTICE_AGENT = 0, BS_NOTICE_PROBLEM = 1 };
void bs_flash_notice(const uint8_t *text, size_t len, int32_t kind);

int32_t bs_clipboard_write_text(const uint8_t *text, size_t len);
// Replaces the general pasteboard contents with a PNG. 1 = ok.
int32_t bs_clipboard_write_png(const uint8_t *png, size_t len);

#endif
