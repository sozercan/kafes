/*
 * Kafes session core: the interface between the Rust RDP core and the macOS app.
 *
 * Threading: call session functions on the main thread. Callbacks run on the session's own
 * thread, clipboard_ready on others as well. Unless ownership is transferred, pointers are only valid until return. No callback
 * runs after kafes_session_free returns, so a callback must not block on the main thread.
 *
 * Coordinates are desktop pixels: (0, 0) is the top-left corner of the session desktop,
 * which the app sizes to the Mac display at its backing resolution.
 */
#ifndef KAFES_H
#define KAFES_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#ifdef __APPLE__
#include <CoreGraphics/CGImage.h>
#include <CoreVideo/CVPixelBuffer.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef struct KafesSession KafesSession;
typedef struct KafesEntra KafesEntra;

/* Borrowed for the life of the process. Used to identify enrollments without an explicit client. */
const char *kafes_entra_default_client_id(void);

/*
 * Use one handle serially. Begin and complete may block, so call them off the main
 * thread. Strings are NUL-terminated. The URL is borrowed until free. Complete
 * consumes the challenge, even on failure. Free the handle once after cancellation,
 * failure, or disconnecting. Error buffers may be NULL.
 * Pass the build's registered redirect URI, whether to use the Company Portal broker,
 * and the saved public profile ID or NULL. The same custom redirect can be used in
 * browser mode, but the broker requires a dedicated registration and silent RDP grant.
 * Safari mode supplies its own ephemeral http://localhost:<port>/ redirect with broker false.
 * If renewal succeeds, profile_id is immediately available and the browser and
 * complete steps must be skipped.
 */
KafesEntra *kafes_entra_begin(const char *host, const char *username, const char *setup,
                               const char *redirect, bool broker, const char *tailcat_helper,
                               const char *tailcat_input, bool tailcat_pairing,
                               bool remember, const char *saved_profile,
                               char *error, size_t error_len);
/* Borrowed public PC identity. Save only after the authenticated RDP connection succeeds. */
const char *kafes_entra_setup(const KafesEntra *handle);
const char *kafes_entra_url(const KafesEntra *handle);
bool kafes_entra_complete(KafesEntra *handle, const char *callback, char *error, size_t error_len);
/* Borrowed until free. NULL until successful completion. */
const char *kafes_entra_profile_id(const KafesEntra *handle);
/* A completed sign-in can be reused for the same PC, tunnel and account until expiry. */
bool kafes_entra_is_current(const KafesEntra *handle);
/* Only after the matching RDP session connects. No credentials cross this interface. */
bool kafes_entra_remember(KafesEntra *handle);
bool kafes_entra_forget(const char *host, const char *username);
/* The same operation with the OSStatus; zero includes an already absent item. */
int32_t kafes_entra_forget_status(const char *host, const char *username);
void kafes_entra_free(KafesEntra *handle);

typedef struct {
    int32_t x;
    int32_t y;
    uint32_t width;
    uint32_t height;
} KafesRect;

typedef struct {
    /* "host" or "host:port". */
    const char *host;
    const char *username;
    const char *password;
    /* May be NULL. */
    const char *domain;
    uint16_t desktop_width;
    uint16_t desktop_height;
    /* Windows display scaling in percent: 100 to 500. */
    uint32_t scale_percent;
    /* The part of the desktop maximized windows may cover. */
    KafesRect work_area;
    /* Request the Windows desktop. Program launches require RemoteApp (false). */
    bool full_desktop;
    /* Send the Command keys as Ctrl (true) or as the Windows key (false). */
    bool command_as_control;
    /* 0 disables redirection, 1 shares Unicode text, 2 also shares images and files. */
    uint32_t clipboard_mode;
    bool audio;
    bool video;
    /* Independent input devices, shared only with macOS permission. */
    bool microphone;
    /* Keep the sound of the default output device out of the microphone. */
    bool remove_echo;
    bool camera;
    /*
     * A window or screen that the user picks on the Mac, as another camera. Needs macOS 14. On iOS,
     * what the broadcast extension of the app puts in the app group that Info.plist names.
     */
    bool screen;
    /* Absolute path to one read/write directory, or NULL/empty to disable. */
    const char *shared_folder;
    /* Absolute path to the Mac files opened in Windows apps, shared read/write as
     * \\tsclient\Kafes, or NULL/empty to disable. */
    const char *opened_files;
    /* Forward print jobs to the default Mac printer. */
    bool printer;
    /* Optional process-lifetime function. Called on a worker thread, possibly
     * after disconnect. Must return promptly and must not use the session. */
    void (*print_failed)(void);
    /* Listen to the helper on the PC, if the app starts it there. */
    bool notifications;
    uint32_t keyboard_layout;
    /* Connect without Network Level Authentication. Only for the mock host. */
    bool insecure;
    /* The server certificates to accept: a KAFES_TRUST_* value. */
    uint32_t server_trust;
    /* With KAFES_TRUST_FINGERPRINT: the certificate's SHA-256 as 64 hex digits. May be NULL otherwise. */
    const char *server_certificate_sha256;
    /* Both NULL for direct RDP. The bundled helper and its private stdin payload otherwise. */
    const char *tailcat_helper;
    const char *tailcat_input;
    /* Give the user of the PC time to allow this Mac. */
    bool tailcat_pairing;
    /* A successfully completed Entra sign-in over Tailcat, or NULL for password sign-in. */
    const KafesEntra *entra;
} KafesConfig;

/*
 * Values of KafesConfig.server_trust. Certificates that a root the Mac trusts issued for
 * the host name always pass; these decide on the rest, such as the self-signed
 * certificate Windows makes for Remote Desktop.
 */
enum {
    /* Nothing is known about the server: accept the certificate it presents. */
    KAFES_TRUST_FIRST_USE = 0,
    /* Accept only certificates the Mac trusts. */
    KAFES_TRUST_AUTHORITY = 1,
    /* Accept only the certificate with the fingerprint in server_certificate_sha256. */
    KAFES_TRUST_FINGERPRINT = 2,
};

/*
 * A program to start. Strings other than `program` may be NULL. Without a working
 * directory, a program that is not an app user model ID starts in the user's profile folder.
 */
typedef struct {
    /* A path on the server, a published alias such as "||notepad", or an app user model ID. */
    const char *program;
    const char *arguments;
    const char *working_directory;
    bool is_app_user_model_id;
} KafesLaunch;

enum {
    KAFES_STATE_CONNECTED = 1,
    KAFES_STATE_RECONNECTING = 2,
    /* The session ended normally. */
    KAFES_STATE_ENDED = 3,
    /* The connection could not be made or was lost. */
    KAFES_STATE_FAILED = 4,
    /*
     * The server presented a certificate the session does not trust, and the session ended
     * before the password was sent. The message is the certificate's SHA-256 as 64
     * lowercase hex digits.
     */
    KAFES_STATE_CERTIFICATE_REFUSED = 5,
    /*
     * Windows signed the session out, so nothing is left running in it. It does that on its
     * own about 20 seconds after the last RemoteApp program closes.
     */
    KAFES_STATE_SIGNED_OUT = 6,
    /* Reconnecting at the last requested desktop dimensions. */
    KAFES_STATE_RESIZE_FALLBACK = 7,
};

/* Values of KafesWindow.show_state. */
enum {
    KAFES_SHOW_HIDDEN = 0,
    KAFES_SHOW_MINIMIZED = 2,
    KAFES_SHOW_MAXIMIZED = 3,
    KAFES_SHOW_NORMAL = 5,
};

typedef struct {
    uint32_t id;
    /* 0 when the window has no owner. */
    uint32_t owner_id;
    /* Win32 WS_* and WS_EX_* bits. */
    uint32_t style;
    uint32_t extended_style;
    uint32_t show_state;
    /* UTF-8. */
    const char *title;
    /* The window before visibility clipping, excluding separately reported resize margins. */
    KafesRect frame;
    /* The part to show, clipped to the desktop. Only meaningful when is_visible. */
    KafesRect visible;
    bool is_visible;
} KafesWindow;

enum {
    KAFES_CURSOR_DEFAULT = 0,
    KAFES_CURSOR_HIDDEN = 1,
    KAFES_CURSOR_BITMAP = 2,
};

typedef struct {
    uint32_t kind;
    uint16_t width;
    uint16_t height;
    uint16_t hotspot_x;
    uint16_t hotspot_y;
    /* RGBA8888 rows, top-down; NULL unless kind is KAFES_CURSOR_BITMAP. */
    const uint8_t *rgba;
    size_t rgba_len;
} KafesCursor;

/* An icon in the notification area, which apps call their tray icon. */
typedef struct {
    /* The window that gets its events. It usually has no other callbacks. */
    uint32_t window_id;
    uint32_t id;
    /* The NOTIFYICON_VERSION the app asked for: 0, 3 or 4. */
    uint32_t version;
    /* UTF-8. */
    const char *tooltip;
    uint32_t width;
    uint32_t height;
    /* RGBA8888 rows, top-down, not premultiplied; NULL before the first icon. */
    const uint8_t *rgba;
    size_t rgba_len;
    /* Not to be shown, but its app can still send balloons and get events. */
    bool hidden;
} KafesNotifyIcon;

/* A notification from the owner of a notification area icon. */
typedef struct {
    uint32_t window_id;
    uint32_t icon_id;
    /* UTF-8. An empty text takes the last one away. */
    const char *title;
    const char *text;
    /* NIIF_* bits. */
    uint32_t flags;
    /* How long to show it, in milliseconds. */
    uint32_t timeout;
} KafesBalloon;

/* A notification from any Windows app, as the helper on the PC sees it. */
typedef struct {
    uint32_t id;
    /* UTF-8. All of them can be empty. */
    const char *app_name;
    /* An app user model ID. */
    const char *app_id;
    const char *title;
    const char *body;
} KafesNotification;

/* A decoded picture to paint into parts of a window. */
typedef struct {
    uint32_t window_id;
    /* The size of the bitmap to fit to the whole window frame, as for window_pixels. */
    uint32_t content_width, content_height;
    /* The top-left part of the picture that fills the content. Column x of the content shows
     * column x * mapped_width / content_width of the picture, rounded down, and rows alike. */
    uint32_t mapped_width, mapped_height;
    /* Whether the pixels are opaque. Otherwise they keep the alpha of the window, and their
     * colors are to be multiplied by it. */
    bool opaque;
    /* In content pixels. They do not overlap. */
    const KafesRect *regions;
    size_t region_count;
    /* A CVPixelBufferRef with an IOSurface of 8-bit luma and interleaved chroma, which are to be
     * converted with the full-range BT.709 transform whatever its attachments say. Retain it to
     * use it after the callback. Nothing writes to it any more. */
    void *pixel_buffer;
} KafesPicture;

typedef struct {
    void *context;
    void (*state)(void *context, uint32_t state, const char *message);
    void (*window_upserted)(void *context, const KafesWindow *window);
    void (*window_deleted)(void *context, uint32_t window_id);
    /*
     * New pixels for `region` of a window's content. The content is content_width by
     * content_height. Fit it to the whole window frame before clipping to the visible part.
     * `region` is in content pixels. `bgra` holds region.width * region.height premultiplied BGRA8888 pixels,
     * row-major, top-down. In full_desktop mode id 0 is the desktop itself,
     * with no preceding window_upserted callback.
     */
    void (*window_pixels)(void *context, uint32_t window_id, uint32_t content_width, uint32_t content_height,
                          KafesRect region, const uint8_t *bgra, size_t bgra_len);
    /* RGBA8888 rows, top-down, not premultiplied. */
    void (*window_icon)(void *context, uint32_t window_id, bool big, uint32_t width, uint32_t height,
                        const uint8_t *rgba, size_t rgba_len);
    /* window_id is 0 when no RemoteApp window is active on the server. */
    void (*active_window)(void *context, uint32_t window_id);
    /* The server's window order, topmost first. */
    void (*z_order)(void *context, const uint32_t *window_ids, size_t count);
    /* Desktop coordinates of the focused text control or caret. */
    void (*text_input_area)(void *context, bool valid, KafesRect area);
    void (*cursor)(void *context, const KafesCursor *cursor);
    void (*application_id)(void *context, uint32_t window_id, const char *application_id);
    void (*launch_result)(void *context, const char *program, bool ok, const char *detail);
    /*
     * The session connected, trusting the server as `trust` (a KAFES_TRUST_* value) says;
     * remember it for the next connection to this host. `sha256` is the certificate's
     * fingerprint as 64 lowercase hex digits with KAFES_TRUST_FINGERPRINT, and NULL
     * otherwise. Called before KAFES_STATE_CONNECTED, after every connection but those with
     * KafesConfig.entra, which checks the PC in another way.
     */
    void (*server_trusted)(void *context, uint32_t trust, const char *sha256);
    /*
     * The user pressed the mouse button on a window's title bar or edge, and Windows left
     * the move or resize to the Mac: `kind` (a KAFES_MOVE_SIZE_* value) says which, and
     * the whole window may be min_width by min_height up to max_width by max_height
     * pixels. For a move, the pointer holds the window grab_x and grab_y pixels from its
     * top-left corner; Windows may have resized the window as the move started, such as
     * when it restores a maximized window. Move the Mac window with the pointer, without
     * sending pointer moves. When
     * the button comes up, send the window's new frame with kafes_window_move, then the
     * pointer position and the button release, which end the move on the server.
     * KAFES_MOVE_SIZE_ENDED says the server ended it, after the release or because it was
     * cancelled, such as with Escape; the window's frame then follows the server again.
     * Moves and resizes started from the window menu follow the keyboard; Windows does
     * those itself and they are not reported.
     */
    void (*move_size)(void *context, uint32_t window_id, uint32_t kind, uint32_t min_width,
                      uint32_t min_height, uint32_t max_width, uint32_t max_height, int32_t grab_x,
                      int32_t grab_y);
    /* Optional alternative for large paints. Same format as window_pixels, but transfers
     * ownership. Call kafes_pixels_free exactly once with the original pointer and length. */
    void (*window_pixels_owned)(void *context, uint32_t window_id, uint32_t content_width,
                                uint32_t content_height, KafesRect region, uint8_t *bgra, size_t bgra_len);
    /* Optional for clients retaining every window paint in order. Copy each row of
     * region from the same columns at source_rows[i] in the previous bitmap.
     * The array contains region.height entries and is borrowed for this call. */
    void (*window_scroll)(void *context, uint32_t window_id, uint32_t content_width,
                          uint32_t content_height, KafesRect region, const uint16_t *source_rows, size_t count);
    /* The next desktop paint starts a new frame after reactivation or graphics reset.
     * The server may have selected the same resolution as before. A RemoteApp session
     * calls this only when the server's desktop has another size than before. */
    void (*desktop_reset)(void *context, uint32_t width, uint32_t height);
    /* A notification area icon is new or changed, which includes hidden or shown again. */
    void (*notify_icon)(void *context, const KafesNotifyIcon *icon);
    /* The icon is gone, or the connection to it is lost. Not called for one that is only hidden. */
    void (*notify_icon_deleted)(void *context, uint32_t window_id, uint32_t icon_id);
    void (*balloon)(void *context, const KafesBalloon *balloon);
    /* A program needs the display to stay on, such as for a video or a call, or no longer.
     * Windows only tells RemoteApp sessions. */
    void (*display_required)(void *context, bool required);
    /* Call kafes_poll_clipboard soon. Not called again before that. */
    void (*clipboard_ready)(void *context);
    void (*notification)(void *context, const KafesNotification *notification);
    /* Dismissed on the PC, or taken back by its app. The ID can be one never seen here. */
    void (*notification_removed)(void *context, uint32_t id);
    /* Windows does not let the helper see notifications. */
    void (*notifications_denied)(void *context);
    /* Whether Windows takes `kafes_touch` now, or only a mouse. A new connection starts without. */
    void (*touch_available)(void *context, bool available);
    /* Optional. Desktop-derived pixels may contain other windows. Defaults to window_pixels. */
    void (*desktop_crop)(void *context, uint32_t window_id, uint32_t content_width,
                         uint32_t content_height, KafesRect region, const uint8_t *bgra, size_t length);
    /* Optional for clients retaining every window paint in order. Comes in place of window_pixels
     * for large H.264 pictures, and changes nothing outside of its regions. */
    void (*window_picture)(void *context, const KafesPicture *picture);
    /* Optional. The paints between a call with true and the next with false belong together.
     * Show them at once, as a scroll is incomplete without the paints after it. */
    void (*frame)(void *context, bool open);
} KafesCallbacks;

/* May be called on any thread, including after the session ends. */
void kafes_pixels_free(uint8_t *bgra, size_t bgra_len);

/* Values of the `kind` argument of the move_size callback (MS-RDPERP RAIL_WMSZ_* values). */
enum {
    KAFES_MOVE_SIZE_ENDED = 0,
    KAFES_MOVE_SIZE_LEFT = 1,
    KAFES_MOVE_SIZE_RIGHT = 2,
    KAFES_MOVE_SIZE_TOP = 3,
    KAFES_MOVE_SIZE_TOP_LEFT = 4,
    KAFES_MOVE_SIZE_TOP_RIGHT = 5,
    KAFES_MOVE_SIZE_BOTTOM = 6,
    KAFES_MOVE_SIZE_BOTTOM_LEFT = 7,
    KAFES_MOVE_SIZE_BOTTOM_RIGHT = 8,
    KAFES_MOVE_SIZE_MOVE = 9,
};

/*
 * Values of the `command` argument of kafes_window_command (Win32 SC_* values).
 * KAFES_COMMAND_CLOSE activates the window first, so its app can ask to save changes.
 */
enum {
    KAFES_COMMAND_MINIMIZE = 0xF020,
    KAFES_COMMAND_MAXIMIZE = 0xF030,
    KAFES_COMMAND_CLOSE = 0xF060,
    KAFES_COMMAND_RESTORE = 0xF120,
};

/*
 * Starts connecting and returns the session, or NULL when the settings are invalid; the
 * reason is then written to `error` (NUL-terminated, truncated to error_len). `launch`
 * may be NULL. The strings are copied.
 */
KafesSession *kafes_session_new(const KafesConfig *config, const KafesLaunch *launch,
                                const KafesCallbacks *callbacks, char *error, size_t error_len);

/* Ends the session and waits for its thread. Safe to call with NULL. */
void kafes_session_free(KafesSession *session);

/* Starts another program in the session. Returns false when it could not be queued. */
bool kafes_session_launch(KafesSession *session, const KafesLaunch *launch);

void kafes_mouse_move(KafesSession *session, uint16_t x, uint16_t y);
/* Buttons: 0 left, 1 middle, 2 right, 3 back, 4 forward. */
void kafes_mouse_button(KafesSession *session, uint16_t x, uint16_t y, uint8_t button, bool pressed);
/* 120 units are one wheel notch; positive is up or right. */
void kafes_mouse_wheel(KafesSession *session, bool vertical, int16_t units);

/* A finger on the screen. */
typedef struct {
    /* Tells it from the other fingers for as long as it is down. */
    uint64_t id;
    /* In microseconds, on any clock that does not go back. */
    uint64_t time;
    /* In pixels of the desktop. */
    int32_t x, y;
    /* A KAFES_TOUCH_* value. */
    uint32_t phase;
} KafesTouch;

enum {
    KAFES_TOUCH_STARTED = 0,
    KAFES_TOUCH_MOVED = 1,
    KAFES_TOUCH_ENDED = 2,
    /* It was not meant for Windows after all. */
    KAFES_TOUCH_CANCELED = 3,
};

/* Sends fingers to Windows, which then acts as on a tablet. Send each one that stays down again
 * at least every tenth of a second, or Windows takes it for gone. */
void kafes_touch(KafesSession *session, const KafesTouch *touches, size_t count);
/* Call when the connection is lost: no finger is down in the next one. */
void kafes_touches_forget(KafesSession *session);

/*
 * Presses or releases a key by its macOS virtual key code (kVK_*), taken as a place on the
 * keyboard. macOS reports two keys of ISO keyboards the other way round: pass
 * kVK_ANSI_Grave for the key left of 1 and kVK_ISO_Section for the key next to left Shift.
 */
void kafes_key(KafesSession *session, uint16_t mac_key_code, bool pressed);
/* Switches Windows to another keyboard layout. Does nothing for 0 or with full_desktop. */
void kafes_keyboard_layout(KafesSession *session, uint32_t layout);
/* Types UTF-8 text composed on the Mac, such as input method output. */
void kafes_text(KafesSession *session, const char *utf8);
/* Releases every key and button the server still thinks is held. */
void kafes_release_all(KafesSession *session);

void kafes_window_activate(KafesSession *session, uint32_t window_id, bool active);
void kafes_window_command(KafesSession *session, uint32_t window_id, uint32_t command);
/*
 * Values of the `message` argument of kafes_notify_event. An app reads the pointer position
 * itself, to open its menu there, so move the pointer first.
 */
enum {
    KAFES_NOTIFY_LEFT_DOWN = 0x201,
    KAFES_NOTIFY_LEFT_UP = 0x202,
    KAFES_NOTIFY_LEFT_DOUBLE_CLICK = 0x203,
    KAFES_NOTIFY_RIGHT_DOWN = 0x204,
    KAFES_NOTIFY_RIGHT_UP = 0x205,
    KAFES_NOTIFY_CONTEXT_MENU = 0x07B,
    KAFES_NOTIFY_SELECT = 0x400,
    KAFES_NOTIFY_BALLOON_SHOW = 0x402,
    KAFES_NOTIFY_BALLOON_HIDE = 0x403,
    KAFES_NOTIFY_BALLOON_TIMEOUT = 0x404,
    KAFES_NOTIFY_BALLOON_CLICK = 0x405,
};
/* Tells the owner of a notification area icon what the user did with it. */
void kafes_notify_event(KafesSession *session, uint32_t window_id, uint32_t icon_id, uint32_t message);
/*
 * Asks the server to move and resize a window to `frame` (the whole window, as in
 * KafesWindow.frame). The server answers with the frame it applied.
 */
void kafes_window_move(KafesSession *session, uint32_t window_id, KafesRect frame);
/* Asks which application owns a window; the answer comes through callbacks.application_id. */
void kafes_window_request_application_id(KafesSession *session, uint32_t window_id);
/* Queue a full desktop size in pixels and scaling in percent. False if no request was queued. */
bool kafes_resize_desktop(KafesSession *session, uint16_t width, uint16_t height, uint32_t scale_percent);
void kafes_set_work_area(KafesSession *session, KafesRect work_area);

/*
 * Call when the Mac goes online or offline, moves to another network or wakes up. An
 * interrupted session reconnects soon after that, and waits while the Mac is offline.
 */
void kafes_network_changed(KafesSession *session, bool online);

/*
 * Stops the pictures while nobody can see them, or asks Windows for all of them again. Sound
 * and shared devices go on. A new connection starts with pictures.
 */
void kafes_set_visible(KafesSession *session, bool visible);

/*
 * Exchanges clipboard changes with the Mac pasteboard. Call a few times a second, to notice
 * what is copied on the Mac, and after callbacks.clipboard_ready.
 */
void kafes_poll_clipboard(KafesSession *session);

/*
 * Only on iOS, where the app reads and writes the pasteboard itself. After kafes_poll_clipboard,
 * call kafes_clipboard_next until it returns KAFES_CLIPBOARD_NONE. `body` gets the text (UTF-8)
 * or image (PNG) that was copied in Windows, before the function returns.
 */
enum {
    KAFES_CLIPBOARD_NONE = 0,
    /* A program in Windows pastes. Call kafes_clipboard_answer once for each of these. */
    KAFES_CLIPBOARD_TEXT_WANTED = 1,
    KAFES_CLIPBOARD_IMAGE_WANTED = 2,
    KAFES_CLIPBOARD_TEXT_COPIED = 3,
    KAFES_CLIPBOARD_IMAGE_COPIED = 4,
};
uint32_t kafes_clipboard_next(KafesSession *session, void *context,
                              void (*body)(void *context, const uint8_t *data, size_t len));
/* NULL if the user refused, or something else was copied since. */
void kafes_clipboard_answer(KafesSession *session, const uint8_t *data, size_t len);
/* Something was copied on iOS. Windows reads it only when a program there pastes it. */
void kafes_clipboard_offer(KafesSession *session, bool text, bool image);

/*
 * Only on iOS, which has no print queue that the core could use. `print` gets the path of each
 * PDF document that Windows prints, on a worker thread and possibly after disconnect. The file is
 * gone once it returns. Call before the first session.
 */
void kafes_set_print_handler(void (*print)(const char *path));

/*
 * Only on iOS, where no helper can be started. `connect` serves a Tailcat connection to `port`
 * the way the helper of the Mac app does, on a thread of its own, and gives up after `seconds`:
 * it reads the two lines of tailcat_input from `descriptor`, writes a zero byte once connected or
 * a one if the PC did not answer in time, and then passes on everything in both directions. It
 * owns the descriptor, and closes it in the end. Give the root folder as the tailcat_helper.
 */
void kafes_set_tunnel_handler(void (*connect)(int descriptor, uint16_t port, uint32_t seconds));

/*
 * Only on iOS. Clears the pictures that the broadcast extension left when iOS ended it. One that
 * runs goes on, unless `end` is set: it was for a connection that is over.
 */
void kafes_screen_clear(bool end);
/* Only on iOS. Call every few seconds while a connection shares the screen, or its broadcast ends. */
void kafes_screen_connected(void);
/*
 * Only on iOS. Whether the user is about to start a broadcast for this connection. It is good for
 * one, and any other start is refused. Call this every second, as it ends by itself after ten.
 */
void kafes_screen_invite(bool invited);
#ifdef __APPLE__
/* iOS only. Select one independent window instead of ReplayKit. NULL ends the presentation. */
bool kafes_screen_window(CGImageRef image);
/* A retained sample from the running front camera. Never starts capture. */
CVPixelBufferRef kafes_camera_preview(void) CF_RETURNS_RETAINED;
#endif

/* Sends log lines at `level` ("error", "warn", "info", "debug", "trace") to stderr. Call once. */
void kafes_init_logging(const char *level);

/*
 * Loads the root certificates macOS trusts, in the background and for the next few minutes, so
 * that a connection doesn't wait for them. Call from any thread, whenever a connection may follow.
 */
void kafes_prepare_connection(void);

#ifdef __cplusplus
}
#endif

#endif /* KAFES_H */
