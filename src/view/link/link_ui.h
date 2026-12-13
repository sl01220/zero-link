// Zero Link: turns the CPZ -> R36S link on and off (screen to the R36S, its buttons back as keys).
#pragma once

#include "lvgl.h"

#include <atomic>
#include <string>
#include <thread>

namespace app { class AssetManager; }

namespace zl {

class LinkUI {
public:
    using QuitFn = void (*)(void* user);
    LinkUI(app::AssetManager& assets, QuitFn quit, void* quit_user);
    ~LinkUI();
    void build();
    bool handle_key(uint32_t key, bool long_pressed);
    void handle_key_release(uint32_t) {}
    void set_key_layer(int) {}
    void mod_tap(int) {}
    void start_autoshot(const std::string& dir);

private:
    struct State { bool on{false}, cable{false}, viewer{false}; };
    void render();
    void toggle();
    void probe();                       // off the UI thread: service, cable, viewer
    static void tick_cb(lv_timer_t* t);
    void tick();
    void save_screen(const std::string& path);
    static void shot_cb(lv_timer_t* t);

    QuitFn quit_;
    void* quit_user_;
    lv_font_t *small_{}, *mid_{}, *big_{};
    lv_obj_t* root_{};
    lv_obj_t* page_{};
    lv_timer_t* timer_{};
    lv_timer_t* shot_timer_{};
    std::string shot_dir_;
    int shot_step_{0};

    std::thread worker_;
    std::atomic<bool> stop_{false}, busy_{false}, want_toggle_{false};
    std::atomic<int> packed_{0};        // State as bits, written by the worker
    int shown_{-1};
    std::string error_;
    std::atomic<bool> error_set_{false};
};

}  // namespace zl
