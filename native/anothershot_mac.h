// Contract between Blood (domain + application) and macOS (this shim).
// Rules: no business logic here. The shim never decides what is a secret.
// All calls happen on the main thread. Text is UTF-8. Image pixels are straight RGBA8,
// tightly packed, top-left origin. Slices are passed as (pointer, size_t).
#ifndef ANOTHERSHOT_MAC_H
#define ANOTHERSHOT_MAC_H

#include <stddef.h>
#include <stdint.h>

typedef struct { double x, y, w, h; } BsRect;

// Events returned by bs_next_event.
enum { BS_EVENT_CAPTURE = 1, BS_EVENT_QUIT = 2, BS_EVENT_CAPTURE_WINDOW = 3, BS_EVENT_CAPTURE_SCREEN = 4,
       BS_EVENT_CAPTURE_SCROLL = 5, BS_EVENT_RECORD = 6 };
// What happened in the review window. Up to DROPPED they are final; the others keep it open.
enum {
    BS_PREVIEW_DISCARD = 0,
    BS_PREVIEW_COPY = 1,
    BS_PREVIEW_SAVE = 2,
    BS_PREVIEW_COPY_TEXT = 3,
    BS_PREVIEW_PIN = 4,
    BS_PREVIEW_DROPPED = 5,  // dragged into another app
    BS_PREVIEW_MARK = 6,
    BS_PREVIEW_UNDO = 7,
    BS_PREVIEW_EDIT = 8,    // replaces annotation `index` with the mark
    BS_PREVIEW_DELETE = 9,  // removes annotation `index`
    BS_PREVIEW_RENDER = 10  // the picture changed and settled: bs_review_offer is due
};
enum { BS_TOOL_HIDE = 0, BS_TOOL_ARROW = 1, BS_TOOL_BOX = 2, BS_TOOL_STEP = 3, BS_TOOL_TEXT = 4, BS_TOOL_SPOT = 5 };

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
// "Capture screen", "Capture scrolling area", "Record", "Keep captures in the corner", "Delete dragged captures", "Open at login" (only inside an app bundle)
// and "Quit". Global hotkeys: Option+Shift+4 area, Option+Shift+3 screen, Option+Shift+5 record,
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
// Skips the desktop, the Dock, the menu bar and Anothershot's own windows.
int32_t bs_select_window(uint32_t *out_window_id);

// What to capture or record. `area` is where it is now, in global display points, top-left origin.
enum { BS_TARGET_AREA = 0, BS_TARGET_WINDOW = 1, BS_TARGET_SCREEN = 2 };
typedef struct {
    BsRect area;
    int32_t kind;
    uint32_t window_id;  // windows only
    uint64_t picture;    // the area as it was when the overlay opened, an image handle. 0 = none
} BsTarget;
// The area overlay, where Space changes to picking a window and back, R picks the last area again,
// C copies the color under the pointer and closes, and the arrows move the pointer by one point
// (ten with Shift). Enter picks the display under the pointer: with `offers_screen` as a target of its own. Without it the
// screen is frozen while the user picks, and an area comes with its picture. 1 = selected, 0 = cancelled.
int32_t bs_select_target(int32_t offers_screen, BsTarget *out);

// Image handles. 0 = failure. Every non-zero handle must be freed once.
uint64_t bs_capture_region(const BsRect *region);
// The window alone, even if other windows cover it, without its shadow.
uint64_t bs_capture_window(uint32_t window_id);
// The whole display that contains the pointer.
uint64_t bs_capture_screen(void);
// The desktop picture of the display that contains the pointer, scaled to width x height. 0 also when
// it is the same as the last time.
uint64_t bs_capture_wallpaper(uint32_t width, uint32_t height);
// Scrolling capture, one at a time. begin outlines the area (as bs_select_region returns it) and
// gives the focus back to the app below. 1 = ok. Enter or the shortcut = done, Esc = cancel.
enum { BS_SCROLL_GO_ON = 0, BS_SCROLL_DONE = 1, BS_SCROLL_CANCELLED = 2 };
int32_t bs_scroll_begin(const BsRect *region);
// The area now, without Anothershot's own windows. An image handle.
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
// The backdrop in use: an index, or -1 for none.
int32_t bs_review_backdrop(void);
// The finished picture, as a PNG, and its name without extension. It goes to the clipboard of this
// Mac only, unless the user copied something else since the last offer, and it can be dragged out.
// 1 = ok.
int32_t bs_review_offer(const uint8_t *png, size_t png_len, const uint8_t *name, size_t name_len);
// Discarding also takes the offered picture off the clipboard. Returns the backdrop in use.
int32_t bs_review_close(void);

// Keeps the image floating above other windows. Drag to move, double-click or Esc to close. 1 = ok.
int32_t bs_pin_image(const uint8_t *rgba, size_t len, uint32_t width, uint32_t height);

// The corner of the screen, where finished captures and videos wait to be dragged into other apps.
// Each has a cross to remove it. 1 = the user turned it on in the menu.
int32_t bs_corner_enabled(void);
// A finished picture, and its name without extension. 1 = ok.
int32_t bs_corner_keep_png(const uint8_t *png, size_t png_len, const uint8_t *name, size_t name_len);
// A picture or a movie that is already saved. 1 = ok.
int32_t bs_corner_keep_file(const uint8_t *path, size_t path_len);

// Screen recording, one at a time: setup, begin, wait, end.
typedef struct {
    int32_t microphone;
    int32_t system_audio;
    int32_t agent;  // started by an agent, so the bar says so
    int32_t camera;
    int32_t shortcuts;  // writes the ones pressed, never what is typed
} BsRecordOptions;
// A window, or the display under the pointer when window_id is 0. 1 = ok.
int32_t bs_record_target(uint32_t window_id, BsTarget *out);
// Lets the user choose the sounds, the camera and the shortcuts, then counts down. 1 = record now, 0 = cancelled.
int32_t bs_record_setup(const BsTarget *target, BsRecordOptions *options);
// Records to a QuickTime movie at `path`, a track per source: the screen, then the camera. The file survives a crash. 1 = ok.
int32_t bs_record_begin(const BsTarget *target, const BsRecordOptions *options, const uint8_t *path, size_t path_len);
// Shows the time, Pause and Stop. Blocks until the user stops, or macOS ends the recording.
void bs_record_wait(void);
// 1 = there is a recording and it is now paused or not, as asked.
int32_t bs_record_pause(int32_t paused);
// Waits until standard input has something to read, with the bar working. 1 = it has (at once if
// nothing is being recorded), 0 = the recording has to end. The only call that any
// thread may make: off the main one it returns 1 at once.
int32_t bs_record_wait_input(void);
// 1 = there is a recording and it has to end, because the user or macOS stopped it.
int32_t bs_record_ended(void);
// Finishes the file. 1 = ok, 0 = nothing usable was recorded.
int32_t bs_record_end(void);
// Next to the movie it writes `path`.pointer: a line `kind seconds x y shape` for each change, where
// kind is m, d or u (moved, button down, button up) and x and y are pixels of the movie. A shortcut
// is a line `k seconds label`, such as "k 3.2500 ⌘S".

// Editor of a recording, one at a time: open, update, then wait (and update) until EXPORT or
// DISCARD, export, close. What the edit means is decided outside: this draws it.
typedef struct {
    double x, y, scale;      // centre of the view and zoom, in movie pixels
    double pointer_x, pointer_y, press;
    int32_t shape;           // of the pointer, 8 = hidden
    int32_t unused;
} BsShot;
// Seconds from..to of the movie. The edited video plays them one after another.
typedef struct {
    double from, to, speed;
} BsClip;
// Seconds of the movie with the camera close.
typedef struct {
    double from, to, scale;
} BsZoom;
// The finished picture: the movie, scaled, with its top left corner at x, y.
typedef struct {
    double x, y, scale, radius;
    uint32_t width, height;
    int32_t backdrop;        // -1 = none
    int32_t format;          // BS_FORMAT_*
    int32_t hides_secrets;   // draws the covers
    int32_t unused;
    double camera_x, camera_y, camera_side;  // the circle's square. Side 0 = hidden
    int32_t subtitles, shortcuts;            // are shown, for the buttons
} BsCanvas;
enum { BS_FORMAT_ORIGINAL = 0, BS_FORMAT_WIDE = 1, BS_FORMAT_SQUARE = 2, BS_FORMAT_TALL = 3 };
// An annotation: a text centred at x, y or an arrow that points at end_x, end_y, in movie pixels.
typedef struct {
    double from, to, x, y, end_x, end_y;
    int32_t kind;            // BS_NOTE_*
    uint32_t text_len;       // its share of the text passed next to the notes
} BsNote;
enum { BS_NOTE_TEXT = 0, BS_NOTE_ARROW = 1 };
// Words at the bottom of the video, during seconds of the movie.
typedef struct {
    double from, to;
    int32_t kind;            // BS_CAPTION_*
    uint32_t text_len;
} BsCaption;
enum { BS_CAPTION_SUBTITLE = 0, BS_CAPTION_SHORTCUT = 1 };
typedef struct {
    int32_t kind;            // BS_EDIT_*
    int32_t index;
    double from, to;
    double x, y, end_x, end_y;  // notes only
} BsEdit;
enum {
    BS_EDIT_EXPORT = 1,
    BS_EDIT_DISCARD = 2,
    BS_EDIT_SPLIT = 3,       // clip `index` at second `from`
    BS_EDIT_CUT = 4,         // remove clip `index`
    BS_EDIT_TRIM = 5,        // clip `index` is now from..to
    BS_EDIT_SPEED = 6,       // the next speed for clip `index`
    BS_EDIT_ZOOM_ADD = 7,    // at second `from`
    BS_EDIT_ZOOM_MOVE = 8,   // zoom `index` is now from..to
    BS_EDIT_ZOOM_SCALE = 9,  // the next scale for zoom `index`
    BS_EDIT_ZOOM_CUT = 10,   // remove zoom `index`
    BS_EDIT_BACKDROP = 11,   // `index`, or -1
    BS_EDIT_FORMAT = 12,     // `index` is BS_FORMAT_*
    BS_EDIT_UNDO = 13,
    BS_EDIT_SECRETS = 14,    // hide them or not
    BS_EDIT_NOTE_ADD = 15,   // kind `index` at second `from`, with its place and bs_editor_text
    BS_EDIT_NOTE_MOVE = 16,  // note `index` is now from..to
    BS_EDIT_NOTE_PLACE = 17, // note `index` is now at x, y, end_x, end_y
    BS_EDIT_NOTE_WRITE = 18, // note `index` now says bs_editor_text
    BS_EDIT_NOTE_CUT = 19,   // remove note `index`
    BS_EDIT_CAMERA = 20,     // the next corner
    BS_EDIT_SUBTITLES = 21,  // show them or not
    BS_EDIT_SHORTCUTS = 22,  // show them or not
    BS_EDIT_SILENCES = 23,   // cut them all out
    BS_EDIT_HEARD = 24,      // bs_editor_words has the words
    BS_EDIT_GIF = 25,        // export as a GIF
};
typedef struct {
    double seconds;
    uint32_t width, height;
    int32_t has_camera, has_sound;
} BsMovieInfo;
// Opens a movie. Without a window it can only be exported. The backdrops are as in bs_review_open. 1 = ok.
int32_t bs_editor_open(const uint8_t *path, size_t path_len, int32_t with_window, const uint8_t *backdrop_rgba,
                       size_t backdrop_len, const BsBackdrops *backdrops, BsMovieInfo *info);
// `shots` has one element per 1/60 s of the movie. 1 = ok.
int32_t bs_editor_update(const BsCanvas *canvas, const BsShot *shots, size_t shot_count, const BsClip *clips,
                         size_t clip_count, const BsZoom *zooms, size_t zoom_count);
// What is drawn over the movie from the next update on. Each list has its texts one after another. 1 = ok.
int32_t bs_editor_overlays(const BsNote *notes, size_t note_count, const uint8_t *note_text, size_t note_text_len,
                           const BsCaption *captions, size_t caption_count, const uint8_t *caption_text,
                           size_t caption_text_len);
// The text that came with the last BsEdit, in UTF-8. Returns the full length; copies only when it fits.
uint64_t bs_editor_text(uint8_t *out, size_t out_len);
// Writes down what is said, on this Mac, in the language the user chose. It listens piece by piece,
// and `cuts` are the seconds of silence between them. BS_EDIT_HEARD follows. 1 = started.
int32_t bs_editor_listen(const double *cuts, size_t count);
// One line per word, `from to word`, in seconds of the movie. Returns the full length; copies only when it fits.
uint64_t bs_editor_words(uint8_t *out, size_t out_len);
// How loud the voice is, in dBFS, one value per `step` seconds. Returns how many; copies only when they fit.
uint64_t bs_editor_levels(double step, double *out, size_t count);
// Blocks until the user changes something, exports or discards. While `busy` it only looks and
// can answer with kind 0.
void bs_editor_wait(BsEdit *edit, int32_t busy);
// The pictures of the open movie, in order, each with the seconds it is on screen. `luma` takes one
// byte per pixel. 1 = ok, 0 = the end, -1 = failure.
int32_t bs_editor_next_frame(uint8_t *luma, size_t len, double *from, double *until);
uint32_t bs_editor_width(void);
// Rows top..bottom of that picture in RGBA. 1 = ok.
int32_t bs_editor_frame_rows(uint32_t top, uint32_t bottom, uint8_t *rgba, size_t len);
// An image over the movie during from..until, with its top left corner at x, y in movie pixels.
typedef struct {
    double from, until, x, y;
    uint64_t pane;           // index in `panes`
} BsCover;
// An RGBA image of width x height at `offset` of the pixels.
typedef struct {
    uint64_t offset;
    uint32_t width, height;
} BsPane;
// Shown from the next update on. `found` is what the user reads. 1 = ok.
int32_t bs_editor_covers(const BsCover *covers, size_t cover_count, const BsPane *panes, size_t pane_count,
                         const uint8_t *rgba, size_t rgba_len, uint32_t found);
// How far the search for secrets is, 0..1, or -1 = it failed.
void bs_editor_progress(double done);
// Writes the edited video as an MP4, with its sounds mixed into one track. Shows the progress.
// 1 = ok, 0 = failed, -1 = the user cancelled.
int32_t bs_editor_export(const uint8_t *path, size_t path_len);
// The edited video as RGBA pictures no wider than `width`, `rate` per second, for a GIF: begin, next
// until it answers 0, end. Shows the progress.
typedef struct {
    uint32_t width, height;
} BsSize;
int32_t bs_editor_stills_begin(uint32_t width, uint32_t rate, BsSize *out);
// 1 = ok, 0 = the end, -1 = failed, -2 = the user cancelled.
int32_t bs_editor_stills_next(uint8_t *rgba, size_t len);
void bs_editor_stills_end(void);
void bs_editor_close(void);
// The picture of a movie at a moment, as an image handle. 0 = failure.
uint64_t bs_movie_frame(const uint8_t *path, size_t path_len, double second);
// Selects the file in the Finder.
void bs_reveal_file(const uint8_t *path, size_t path_len);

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
