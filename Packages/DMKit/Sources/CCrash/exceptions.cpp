// A C++ exception nobody caught: what it says is known here only.
#if defined(__APPLE__)
#include "CCrash.h"
#include <exception>
#include <string>
#include <typeinfo>

static std::terminate_handler before;

static void ended() {
    try {
        if (auto current = std::current_exception()) std::rethrow_exception(current);
    } catch (std::exception const &e) {
        indium_crash_note((std::string(typeid(e).name()) + ": " + e.what()).c_str());
    } catch (...) {
        // Objective-C's tells its own handler.
    }
    if (before) before();
    std::abort();
}

extern "C" void indium_crash_watch_exceptions(void) { before = std::set_terminate(ended); }
#endif
