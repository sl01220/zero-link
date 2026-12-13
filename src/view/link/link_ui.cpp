// Zero Link: turns the CPZ -> R36S link on and off.
// The link itself is zero-link.service (root: reads the screen, makes the virtual keyboard, gives
// usb0 its address). This app only starts/stops it; it keeps running after the app is closed.
#include "link_ui.h"

#include <png.h>
#include <fcntl.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#include <vector>

extern "C" {
extern const lv_font_t velvet_ter_b14;
extern const lv_font_t velvet_ter_b16;
extern const lv_font_t velvet_ter_b18;
}

namespace zl {
namespace {

constexpr uint32_t kBg = 0x000000, kDark = 0x262626, kWhite = 0xffffff, kGrey = 0x999999, kInk = 0x000000,
                   kGreen = 0x3fb950, kAmber = 0xffb020;
lv_color_t C(uint32_t hex) { return lv_color_hex(hex); }
lv_font_t* fnt(const lv_font_t& f) { return const_cast<lv_font_t*>(&f); }

lv_obj_t* plain(lv_obj_t* parent) {
    lv_obj_t* o = lv_obj_create(parent);
    lv_obj_remove_style_all(o);
    lv_obj_remove_flag(o, LV_OBJ_FLAG_SCROLLABLE);
    return o;
}
lv_obj_t* pill(lv_obj_t* parent, int32_t x, int32_t y, int32_t w, int32_t h, uint32_t color) {
    lv_obj_t* o = plain(parent);
    lv_obj_set_pos(o, x, y);
    lv_obj_set_size(o, w, h);
    lv_obj_set_style_bg_color(o, C(color), 0);
    lv_obj_set_style_bg_opa(o, LV_OPA_COVER, 0);
    lv_obj_set_style_radius(o, h / 2, 0);
    return o;
}
lv_obj_t* label(lv_obj_t* parent, const char* text, lv_font_t* font, uint32_t color, int32_t x, int32_t y) {
    lv_obj_t* l = lv_label_create(parent);
    lv_label_set_text(l, text);
    lv_obj_set_style_text_font(l, font, 0);
    lv_obj_set_style_text_color(l, C(color), 0);
    lv_obj_set_pos(l, x, y);
    return l;
}
int32_t text_width(lv_obj_t* l) {
    lv_obj_update_layout(l);
    return lv_obj_get_width(l);
}
lv_obj_t* text_pill(lv_obj_t* parent, const char* text, lv_font_t* font, uint32_t bg, uint32_t fg, int32_t x, int32_t y, int32_t h, int32_t pad) {
    lv_obj_t* p = pill(parent, x, y, 10, h, bg);
    lv_obj_t* l = label(p, text, font, fg, pad, (h - lv_font_get_line_height(font)) / 2);
    lv_obj_set_width(p, text_width(l) + pad * 2);
    return p;
}

// runs argv, returns its exit status (or -1)
int run(const char* const argv[]) {
    pid_t pid = fork();
    if (pid == 0) {
        int dn = open("/dev/null", O_WRONLY);
        if (dn >= 0) { dup2(dn, 1); dup2(dn, 2); }
        execv(argv[0], const_cast<char* const*>(argv));
        _exit(127);
    }
    if (pid < 0) return -1;
    int st = 0;
    if (waitpid(pid, &st, 0) < 0) return -1;
    return WIFEXITED(st) ? WEXITSTATUS(st) : -1;
}

bool write_png(const std::string& path, lv_draw_buf_t* snap) {
    FILE* fp = std::fopen(path.c_str(), "wb");
    if (!fp) return false;
    png_structp png = png_create_write_struct(PNG_LIBPNG_VER_STRING, nullptr, nullptr, nullptr);
    png_infop info = png ? png_create_info_struct(png) : nullptr;
    if (!png || !info || setjmp(png_jmpbuf(png))) {
        if (png) png_destroy_write_struct(&png, info ? &info : nullptr);
        std::fclose(fp);
        return false;
    }
    const auto w = snap->header.w, h = snap->header.h;
    png_init_io(png, fp);
    png_set_IHDR(png, info, w, h, 8, PNG_COLOR_TYPE_RGBA, PNG_INTERLACE_NONE, PNG_COMPRESSION_TYPE_DEFAULT, PNG_FILTER_TYPE_DEFAULT);
    png_write_info(png, info);
    std::vector<uint8_t> row(w * 4);
    const auto* src = static_cast<const uint8_t*>(snap->data);
    for (uint32_t y = 0; y < h; ++y) {
        const uint8_t* s = src + y * snap->header.stride;
        for (uint32_t x = 0; x < w; ++x) {
            row[x * 4 + 0] = s[x * 4 + 2];
            row[x * 4 + 1] = s[x * 4 + 1];
            row[x * 4 + 2] = s[x * 4 + 0];
            row[x * 4 + 3] = 255;
        }
        png_write_row(png, row.data());
    }
    png_write_end(png, nullptr);
    png_destroy_write_struct(&png, &info);
    std::fclose(fp);
    return true;
}

int pack(bool on, bool cable, bool viewer) { return (on ? 1 : 0) | (cable ? 2 : 0) | (viewer ? 4 : 0) | 8; }

}  // namespace

LinkUI::LinkUI(app::AssetManager&, QuitFn quit, void* quit_user) : quit_(quit), quit_user_(quit_user) {}

LinkUI::~LinkUI() {
    stop_ = true;
    if (worker_.joinable()) worker_.join();
    if (timer_) lv_timer_delete(timer_);
    if (shot_timer_) lv_timer_delete(shot_timer_);
}

void LinkUI::build() {
    small_ = fnt(velvet_ter_b14);
    mid_ = fnt(velvet_ter_b16);
    big_ = fnt(velvet_ter_b18);
    root_ = lv_obj_create(nullptr);
    lv_obj_remove_style_all(root_);
    lv_obj_remove_flag(root_, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_style_bg_color(root_, C(kBg), 0);
    lv_obj_set_style_bg_opa(root_, LV_OPA_COVER, 0);
    lv_screen_load(root_);
    if (const char* f = std::getenv("ZL_FAKE")) {      // desktop pictures: "on,cable,viewer" bits
        packed_ = pack(std::strstr(f, "on"), std::strstr(f, "cable"), std::strstr(f, "viewer"));
    } else {
        worker_ = std::thread([this] { probe(); });
    }
    render();
    timer_ = lv_timer_create(tick_cb, 100, this);
}

// ---------------------------------------------------------------- the worker

void LinkUI::probe() {
    int n = 0;
    while (!stop_) {
        if (want_toggle_.exchange(false)) {
            const bool on = packed_ & 1;
            const char* argv[] = {"/usr/bin/sudo", "-n", "/usr/bin/systemctl", on ? "stop" : "start", "zero-link.service", nullptr};
            if (run(argv) != 0) { error_ = on ? "Couldn't stop the link" : "Couldn't start the link"; error_set_ = true; }
            busy_ = false;
            n = 0;
        }
        if (n-- <= 0) {
            n = 10;                                     // every second
            const char* argv[] = {"/usr/bin/systemctl", "is-active", "--quiet", "zero-link.service", nullptr};
            const bool on = run(argv) == 0;
            struct stat st{};
            const bool cable = stat("/sys/class/net/usb0", &st) == 0;
            bool viewer = false;
            if (FILE* f = std::fopen("/run/zero-link/state", "r")) {
                char line[64] = {};
                viewer = std::fgets(line, sizeof line, f) && std::strncmp(line, "viewer", 6) == 0;
                std::fclose(f);
            }
            packed_ = pack(on, cable, on && viewer);
        }
        usleep(100000);
    }
}

void LinkUI::toggle() {
    if (busy_ || std::getenv("ZL_FAKE")) return;
    busy_ = true;
    error_.clear();
    want_toggle_ = true;
    render();
}

// ---------------------------------------------------------------- the screen

void LinkUI::render() {
    if (page_) lv_obj_delete(page_);
    page_ = plain(root_);
    lv_obj_set_size(page_, 320, 170);
    const int s = packed_;
    const bool known = s & 8, on = s & 1, cable = s & 2, viewer = s & 4;
    shown_ = s;

    text_pill(page_, "Zero Link", small_, kWhite, kInk, 4, 4, 20, 10);
    // status pill, top right: a dot for state, then the word
    {
        const char* w = !known ? "..." : busy_ ? (on ? "Stopping" : "Starting") : on ? "On" : "Off";
        lv_obj_t* p = pill(page_, 0, 4, 10, 20, kDark);
        lv_obj_t* l = label(p, w, small_, kWhite, 22, 3);
        const int32_t pw = text_width(l) + 32;
        lv_obj_set_width(p, pw);
        lv_obj_set_x(p, 316 - pw);
        pill(p, 8, 6, 8, 8, on ? (viewer ? kGreen : kAmber) : 0x5a5a5a);
    }

    const char* head;
    const char* line1;
    const char* line2;
    if (!on) {
        head = "The link is off";
        line1 = "Shows this screen on the R36S and";
        line2 = "lets its buttons work the CPZ.";
    } else if (viewer) {
        head = "R36S connected";
        line1 = "Its screen shows the CPZ now.";
        line2 = "Leave this app: the link keeps on.";
    } else if (cable) {
        head = "Open Zero Link on the R36S";
        line1 = "The cable is in. Start the app";
        line2 = "from Ports on the R36S.";
    } else {
        head = "Waiting for the R36S";
        line1 = "Cable: R36S on first, then plug in.";
        line2 = "Wi-Fi: same network, open Zero Link.";
    }
    lv_obj_t* h = label(page_, head, big_, kWhite, 0, 46);
    lv_obj_set_x(h, (320 - text_width(h)) / 2);
    lv_obj_t* a = label(page_, line1, small_, kGrey, 0, 80);
    lv_obj_set_x(a, (320 - text_width(a)) / 2);
    lv_obj_t* b = label(page_, line2, small_, kGrey, 0, 98);
    lv_obj_set_x(b, (320 - text_width(b)) / 2);
    if (error_set_) {
        lv_obj_t* e = label(page_, error_.c_str(), small_, kAmber, 0, 122);
        lv_obj_set_x(e, (320 - text_width(e)) / 2);
    }

    // hints, right-aligned on the bottom line
    const std::vector<std::pair<const char*, const char*>> items = {{"OK", on ? "Turn off" : "Turn on"}, {"ESC", "Back"}};
    int32_t x = 316;
    for (auto it = items.rbegin(); it != items.rend(); ++it) {
        lv_obj_t* t = label(page_, it->second, small_, kGrey, 0, 152);
        x -= text_width(t);
        lv_obj_set_x(t, x);
        x -= 4;
        lv_obj_t* cap = text_pill(page_, it->first, small_, kWhite, kInk, 0, 151, 16, 5);
        lv_obj_update_layout(cap);
        x -= lv_obj_get_width(cap);
        lv_obj_set_x(cap, x);
        x -= 10;
    }
}

bool LinkUI::handle_key(uint32_t key, bool long_pressed) {
    if (long_pressed) {
        if (key == LV_KEY_ESC && quit_) quit_(quit_user_);
        return true;
    }
    if (key == LV_KEY_ESC) { if (quit_) quit_(quit_user_); return true; }
    if (key == LV_KEY_ENTER) { toggle(); return true; }
    return true;
}

void LinkUI::tick_cb(lv_timer_t* t) { static_cast<LinkUI*>(lv_timer_get_user_data(t))->tick(); }

void LinkUI::tick() {
    if (packed_ != shown_ || (!busy_ && error_set_ && shown_ == -1)) render();
    static bool was_busy = false;
    if (was_busy && !busy_) render();
    was_busy = busy_;
}

// ---------------------------------------------------------------- desktop pictures

void LinkUI::save_screen(const std::string& path) {
    lv_draw_buf_t* snap = lv_snapshot_take(lv_screen_active(), LV_COLOR_FORMAT_ARGB8888);
    if (snap) {
        std::printf("[link] shot %s %s\n", path.c_str(), write_png(path, snap) ? "ok" : "FAILED");
        lv_draw_buf_destroy(snap);
    }
}

// ZL_SHOTS=<dir>: saves link.png after a moment, then quits. Desktop testing only.
void LinkUI::start_autoshot(const std::string& dir) {
    shot_dir_ = dir;
    shot_timer_ = lv_timer_create(shot_cb, 600, this);
}

void LinkUI::shot_cb(lv_timer_t* t) {
    auto* self = static_cast<LinkUI*>(lv_timer_get_user_data(t));
    const char* name = std::getenv("ZL_SHOT_NAME");
    self->save_screen(self->shot_dir_ + "/" + (name ? name : "link") + ".png");
    lv_timer_delete(t);
    self->shot_timer_ = nullptr;
    if (self->quit_) self->quit_(self->quit_user_);
}

}  // namespace zl
