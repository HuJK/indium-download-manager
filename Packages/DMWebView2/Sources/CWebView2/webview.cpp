#define _WIN32_WINNT 0x0A00
#define NOMINMAX
#include "CWebView2.h"

#include <windows.h>
#include <windowsx.h>

#include <WebView2.h>
#include <dcomp.h>
#include <shlwapi.h>

#include <functional>
#include <map>
#include <memory>
#include <string>
#include <utility>
#include <vector>

namespace {

// MARK: Words

std::wstring wide(char const *text) {
    int const size = MultiByteToWideChar(CP_UTF8, 0, text, -1, nullptr, 0);
    std::wstring out(size > 0 ? size - 1 : 0, L'\0');
    if (size > 1) MultiByteToWideChar(CP_UTF8, 0, text, -1, &out[0], size);
    return out;
}

std::string narrow(wchar_t const *text) {
    if (!text) return "";
    int const size = WideCharToMultiByte(CP_UTF8, 0, text, -1, nullptr, 0, nullptr, nullptr);
    std::string out(size > 0 ? size - 1 : 0, '\0');
    if (size > 1) WideCharToMultiByte(CP_UTF8, 0, text, -1, &out[0], size, nullptr, nullptr);
    return out;
}

/// What a `get_...` gives, which the caller frees.
template <class Get> std::string text(Get get) {
    LPWSTR given = nullptr;
    if (FAILED(get(&given)) || !given) return "";
    std::string out = narrow(given);
    CoTaskMemFree(given);
    return out;
}

/// {"name": "value", ...}: numbers and the like go as words, too.
struct Object {
    std::string out = "{";
    Object &add(char const *name, std::string const &value) {
        if (out.size() > 1) out += ',';
        quote(name);
        out += ':';
        quote(value);
        return *this;
    }
    std::string end() { return out + "}"; }

private:
    void quote(std::string const &value) {
        out += '"';
        for (unsigned char c : value) {
            if (c == '"' || c == '\\') (out += '\\') += char(c);
            else if (c < 0x20) {
                char code[8];
                std::snprintf(code, sizeof code, "\\u%04x", c);
                out += code;
            } else out += char(c);
        }
        out += '"';
    }
};

// MARK: COM

template <class I> struct Ref {
    I *it = nullptr;
    Ref() = default;
    explicit Ref(I *other, bool given = false) : it(other) { if (it && !given) it->AddRef(); }
    Ref(Ref const &other) : Ref(other.it) {}
    Ref(Ref &&other) noexcept : it(other.it) { other.it = nullptr; }
    Ref &operator=(Ref other) { std::swap(it, other.it); return *this; }
    ~Ref() { if (it) it->Release(); }
    I *operator->() const { return it; }
    explicit operator bool() const { return it != nullptr; }
    I **out() { *this = Ref(); return &it; }
    template <class Other> Ref<Other> as(IID const &id) const {
        Ref<Other> other;
        if (it) it->QueryInterface(id, reinterpret_cast<void **>(&other.it));
        return other;
    }
};
#define AS(ref, type) (ref).as<type>(IID_##type)

/// One of the engine's handlers, which runs a closure.
template <class I, class... A> class Handler final : public I {
    std::function<void(A...)> run;
    IID id;
    LONG count = 1;

public:
    Handler(IID const &id, std::function<void(A...)> run) : run(std::move(run)), id(id) {}
    virtual ~Handler() = default;
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID wanted, void **out) override {
        if (!IsEqualIID(wanted, IID_IUnknown) && !IsEqualIID(wanted, id)) return *out = nullptr, E_NOINTERFACE;
        AddRef();
        *out = static_cast<I *>(this);
        return S_OK;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return InterlockedIncrement(&count); }
    ULONG STDMETHODCALLTYPE Release() override {
        LONG const left = InterlockedDecrement(&count);
        if (left == 0) delete this;
        return left;
    }
    HRESULT STDMETHODCALLTYPE Invoke(A... values) override {
        // The page may go away meanwhile, and this with it.
        AddRef();
        run(values...);
        Release();
        return S_OK;
    }
};
/// For the length of a call.
#define HANDLER(type, ...) Ref<type>(new Handler<type, __VA_ARGS__>
#define EVENT(type, args, closure) Ref<type>(new Handler<type, ICoreWebView2 *, args *>(IID_##type, closure), true).it

/// A scheme of the app's own.
class Scheme final : public ICoreWebView2CustomSchemeRegistration {
    std::wstring name;
    LONG count = 1;

public:
    explicit Scheme(std::wstring name) : name(std::move(name)) {}
    virtual ~Scheme() = default;
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID wanted, void **out) override {
        if (!IsEqualIID(wanted, IID_IUnknown) && !IsEqualIID(wanted, IID_ICoreWebView2CustomSchemeRegistration)) return *out = nullptr, E_NOINTERFACE;
        AddRef();
        *out = this;
        return S_OK;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return InterlockedIncrement(&count); }
    ULONG STDMETHODCALLTYPE Release() override {
        LONG const left = InterlockedDecrement(&count);
        if (left == 0) delete this;
        return left;
    }
    HRESULT STDMETHODCALLTYPE get_SchemeName(LPWSTR *out) override { return SHStrDupW(name.c_str(), out); }
    HRESULT STDMETHODCALLTYPE get_TreatAsSecure(BOOL *out) override { return *out = TRUE, S_OK; }
    HRESULT STDMETHODCALLTYPE put_TreatAsSecure(BOOL) override { return S_OK; }
    // Its own pages, and nobody else's.
    HRESULT STDMETHODCALLTYPE GetAllowedOrigins(UINT32 *size, LPWSTR **out) override {
        *size = 0;
        *out = static_cast<LPWSTR *>(CoTaskMemAlloc(sizeof(LPWSTR)));
        if (!*out) return E_OUTOFMEMORY;
        *size = 1;
        return SHStrDupW((name + L"://*").c_str(), *out);
    }
    HRESULT STDMETHODCALLTYPE SetAllowedOrigins(UINT32, LPCWSTR *) override { return S_OK; }
    HRESULT STDMETHODCALLTYPE get_HasAuthorityComponent(BOOL *out) override { return *out = TRUE, S_OK; }
    HRESULT STDMETHODCALLTYPE put_HasAuthorityComponent(BOOL) override { return S_OK; }
};

class Options final : public ICoreWebView2EnvironmentOptions, public ICoreWebView2EnvironmentOptions3, public ICoreWebView2EnvironmentOptions4 {
    std::wstring arguments;
    std::vector<std::wstring> schemes;
    LONG count = 1;

public:
    Options(std::wstring arguments, std::vector<std::wstring> schemes) : arguments(std::move(arguments)), schemes(std::move(schemes)) {}
    virtual ~Options() = default;
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID wanted, void **out) override {
        if (IsEqualIID(wanted, IID_IUnknown) || IsEqualIID(wanted, IID_ICoreWebView2EnvironmentOptions)) *out = static_cast<ICoreWebView2EnvironmentOptions *>(this);
        else if (IsEqualIID(wanted, IID_ICoreWebView2EnvironmentOptions3)) *out = static_cast<ICoreWebView2EnvironmentOptions3 *>(this);
        else if (IsEqualIID(wanted, IID_ICoreWebView2EnvironmentOptions4)) *out = static_cast<ICoreWebView2EnvironmentOptions4 *>(this);
        else return *out = nullptr, E_NOINTERFACE;
        AddRef();
        return S_OK;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return InterlockedIncrement(&count); }
    ULONG STDMETHODCALLTYPE Release() override {
        LONG const left = InterlockedDecrement(&count);
        if (left == 0) delete this;
        return left;
    }
    HRESULT STDMETHODCALLTYPE get_AdditionalBrowserArguments(LPWSTR *out) override { return SHStrDupW(arguments.c_str(), out); }
    HRESULT STDMETHODCALLTYPE put_AdditionalBrowserArguments(LPCWSTR) override { return S_OK; }
    HRESULT STDMETHODCALLTYPE get_Language(LPWSTR *out) override { return *out = nullptr, S_OK; }
    HRESULT STDMETHODCALLTYPE put_Language(LPCWSTR) override { return S_OK; }
    // The oldest engine that has all that is used here.
    HRESULT STDMETHODCALLTYPE get_TargetCompatibleBrowserVersion(LPWSTR *out) override { return SHStrDupW(L"120.0.2210.55", out); }
    HRESULT STDMETHODCALLTYPE put_TargetCompatibleBrowserVersion(LPCWSTR) override { return S_OK; }
    HRESULT STDMETHODCALLTYPE get_AllowSingleSignOnUsingOSPrimaryAccount(BOOL *out) override { return *out = FALSE, S_OK; }
    HRESULT STDMETHODCALLTYPE put_AllowSingleSignOnUsingOSPrimaryAccount(BOOL) override { return S_OK; }
    // What was on a page that crashed is not sent to Microsoft.
    HRESULT STDMETHODCALLTYPE get_IsCustomCrashReportingEnabled(BOOL *out) override { return *out = TRUE, S_OK; }
    HRESULT STDMETHODCALLTYPE put_IsCustomCrashReportingEnabled(BOOL) override { return S_OK; }
    HRESULT STDMETHODCALLTYPE GetCustomSchemeRegistrations(UINT32 *size, ICoreWebView2CustomSchemeRegistration ***out) override {
        *size = 0;
        *out = nullptr;
        if (schemes.empty()) return S_OK;
        *out = static_cast<ICoreWebView2CustomSchemeRegistration **>(CoTaskMemAlloc(schemes.size() * sizeof(void *)));
        if (!*out) return E_OUTOFMEMORY;
        for (std::wstring const &scheme : schemes) (*out)[(*size)++] = new Scheme(scheme);
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE SetCustomSchemeRegistrations(UINT32, ICoreWebView2CustomSchemeRegistration **) override { return S_OK; }
};

// MARK: The thread

using Task = std::function<void()>;
indium_web_ear ear;
HWND bell;
UINT const ring = WM_APP + 1;
/// What puts pages on screen. None where nobody is logged in (tests): there the engine has a window of its own in ours.
IDCompositionDesktopDevice *composer;

void run(Task task) { PostMessageW(bell, ring, 0, reinterpret_cast<LPARAM>(new Task(std::move(task)))); }

void run_and_wait(Task task) { SendMessageW(bell, ring, 0, reinterpret_cast<LPARAM>(new Task(std::move(task)))); }

LRESULT CALLBACK rings(HWND window, UINT message, WPARAM a, LPARAM b) {
    if (message != ring) return DefWindowProcW(window, message, a, b);
    std::unique_ptr<Task> task(reinterpret_cast<Task *>(b));
    (*task)();
    return 0;
}

struct Place {
    std::wstring folder, arguments;
    /// The app's own.
    std::vector<std::wstring> schemes;
    Ref<ICoreWebView2Environment> environment;
    HRESULT failure = S_OK;
    /// Until there is one.
    std::vector<Task> waiting;
    /// Whether its processes run, and whether it is to go when they have ended.
    bool runs = false, ends = false;
};

struct Page {
    int64_t id;
    std::shared_ptr<Place> place;
    /// Where it is while nobody sees it.
    HWND home = nullptr;
    Ref<ICoreWebView2Controller> controller;
    /// The page is a part of our window's picture, not a window of the engine's in it, and gets the mouse from us: the screens' library has a
    /// window of its own over all views, and hands on to them what is meant for them.
    Ref<ICoreWebView2CompositionController> composition;
    Ref<IDCompositionVisual2> visual;
    Ref<IDCompositionTarget> target;
    Ref<ICoreWebView2> web;
    bool isClosed = false;
    /// The system's keyboard focus is in it; it gets it back.
    bool hasKeys = false, isOwedKeys = false;
    /// The mouse buttons (MK_...) that were pressed on it, and not let go yet.
    WPARAM held = 0;
    /// The system says when the mouse leaves the window: it does so once for each time it is asked.
    bool isOver = false;
    std::vector<Task> waiting;

    void tell(char const *what, std::string const &a = "", std::string const &b = "", int64_t number = 0, int64_t wait = 0) const {
        if (!isClosed) ear(id, what, a.c_str(), b.c_str(), number, wait);
    }
};
using PageRef = std::shared_ptr<Page>;

std::map<int64_t, std::shared_ptr<Place>> places;
std::map<int64_t, PageRef> pages;
/// Where somebody sees pages: those that are there, those that are still to come, and those that are gone.
std::map<int64_t, HWND> frames;
std::map<int64_t, Ref<ICoreWebView2DownloadOperation>> downloads;
HRESULT(STDAPICALLTYPE *make_environment)(PCWSTR, PCWSTR, ICoreWebView2EnvironmentOptions *, ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler *);

/// What the engine waits for.
struct Answer {
    bool yes = false;
    std::string text;
    int64_t number = 0;
    // `indium_web_respond`
    int status = 0;
    std::string headers, body;
};
std::map<int64_t, std::function<void(Answer const &)>> waits;
int64_t last;

int64_t wait(std::function<void(Answer const &)> then) {
    waits[++last] = std::move(then);
    return last;
}
void answered(int64_t wait, Answer const &answer) {
    auto const found = waits.find(wait);
    if (found == waits.end()) return;
    auto const then = std::move(found->second);
    waits.erase(found);
    then(answer);
}

/// Now, or when the page is there.
void with(int64_t id, std::function<void(Page &)> task) {
    run([=] {
        auto const found = pages.find(id);
        if (found == pages.end()) return;
        PageRef const page = found->second;
        if (page->web) task(*page);
        else page->waiting.push_back([page, task] { if (!page->isClosed) task(*page); });
    });
}

// MARK: What a page says

std::string scheme_of(std::string const &url) {
    std::string out;
    for (char c : url) {
        if (c == ':') return out;
        out += char(std::tolower(static_cast<unsigned char>(c)));
    }
    return "";
}

bool is_own(Page const &page, std::string const &url) {
    std::wstring const scheme = wide(scheme_of(url).c_str());
    for (std::wstring const &own : page.place->schemes) if (own == scheme) return true;
    return false;
}

bool is_page(Page const &page, std::string const &url) {
    std::string const scheme = scheme_of(url);
    for (char const *known : {"http", "https", "about", "blob", "data", "javascript", "chrome-error"}) if (scheme == known) return true;
    return is_own(page, url);
}

std::string content(IStream *stream) {
    std::string out;
    if (!stream) return out;
    char chunk[65536];
    ULONG got = 0;
    while (SUCCEEDED(stream->Read(chunk, sizeof chunk, &got)) && got > 0) out.append(chunk, got);
    return out;
}

/// `answered`: a method's end. a: why it failed, or ""; b: what came of it.
void call(Page &page, std::string const &session, std::string const &method, std::string const &parameters, int64_t number) {
    int64_t const id = page.id;
    auto done = Ref<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler>(
        new Handler<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler, HRESULT, LPCWSTR>(IID_ICoreWebView2CallDevToolsProtocolMethodCompletedHandler, [id, number](HRESULT result, LPCWSTR json) {
            char code[32] = "";
            if (FAILED(result)) std::snprintf(code, sizeof code, "0x%08lx", static_cast<unsigned long>(result));
            ear(id, "answered", code, narrow(json).c_str(), number, 0);
        }), true);
    HRESULT result;
    if (session.empty()) result = page.web->CallDevToolsProtocolMethod(wide(method.c_str()).c_str(), wide(parameters.c_str()).c_str(), done.it);
    else {
        auto const web = AS(page.web, ICoreWebView2_11);
        result = web ? web->CallDevToolsProtocolMethodForSession(wide(session.c_str()).c_str(), wide(method.c_str()).c_str(), wide(parameters.c_str()).c_str(), done.it) : E_NOTIMPL;
    }
    if (FAILED(result)) done->Invoke(result, L"");
}

void began(PageRef const &page, ICoreWebView2DownloadStartingEventArgs *given) {
    Ref<ICoreWebView2DownloadStartingEventArgs> args(given);
    Ref<ICoreWebView2DownloadOperation> download;
    Ref<ICoreWebView2Deferral> later;
    args->put_Handled(TRUE);
    if (FAILED(args->get_DownloadOperation(download.out())) || FAILED(args->GetDeferral(later.out()))) return void(args->put_Cancel(TRUE));
    int64_t const id = ++last, owner = page->id;
    INT64 total = -1;
    download->get_TotalBytesToReceive(&total);
    downloads[id] = download;
    EventRegistrationToken token;
    download->add_BytesReceivedChanged(Ref<ICoreWebView2BytesReceivedChangedEventHandler>(new Handler<ICoreWebView2BytesReceivedChangedEventHandler, ICoreWebView2DownloadOperation *, IUnknown *>(IID_ICoreWebView2BytesReceivedChangedEventHandler, [id, owner](ICoreWebView2DownloadOperation *it, IUnknown *) {
        INT64 bytes = 0, all = -1;
        it->get_BytesReceived(&bytes);
        it->get_TotalBytesToReceive(&all);
        ear(owner, "received", std::to_string(bytes).c_str(), std::to_string(all).c_str(), id, 0);
    }), true).it, &token);
    download->add_StateChanged(Ref<ICoreWebView2StateChangedEventHandler>(new Handler<ICoreWebView2StateChangedEventHandler, ICoreWebView2DownloadOperation *, IUnknown *>(IID_ICoreWebView2StateChangedEventHandler, [id, owner](ICoreWebView2DownloadOperation *it, IUnknown *) {
        COREWEBVIEW2_DOWNLOAD_STATE state;
        if (FAILED(it->get_State(&state)) || state == COREWEBVIEW2_DOWNLOAD_STATE_IN_PROGRESS) return;
        COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON reason = COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_NONE;
        it->get_InterruptReason(&reason);
        ear(owner, "saved", state == COREWEBVIEW2_DOWNLOAD_STATE_COMPLETED ? "" : std::to_string(int(reason)).c_str(), "", id, 0);
        downloads.erase(id);
    }), true).it, &token);
    // `download`: a: what it is; number: its own. Answer: where to (yes), or not at all.
    page->tell("download", Object().add("url", text([&](LPWSTR *out) { return download->get_Uri(out); })).add("disposition", text([&](LPWSTR *out) { return download->get_ContentDisposition(out); }))
                               .add("type", text([&](LPWSTR *out) { return download->get_MimeType(out); })).add("path", text([&](LPWSTR *out) { return args->get_ResultFilePath(out); })).add("size", std::to_string(total)).end(),
               "", id, wait([args, later, id](Answer const &answer) {
                   if (answer.yes) args->put_ResultFilePath(wide(answer.text.c_str()).c_str());
                   else {
                       args->put_Cancel(TRUE);
                       downloads.erase(id);
                   }
                   later->Complete();
               }));
}

/// `own`: a request of a page to the app itself. a: what it is, b: its body, number: its size. Answer: `indium_web_respond`.
void own(PageRef const &page, ICoreWebView2WebResourceRequestedEventArgs *given) {
    Ref<ICoreWebView2WebResourceRequestedEventArgs> args(given);
    Ref<ICoreWebView2WebResourceRequest> request;
    Ref<ICoreWebView2Deferral> later;
    if (FAILED(args->get_Request(request.out()))) return;
    std::string const url = text([&](LPWSTR *out) { return request->get_Uri(out); });
    if (!is_own(*page, url) || FAILED(args->GetDeferral(later.out()))) return;
    Ref<IStream> stream;
    request->get_Content(stream.out());
    std::string const body = content(stream.it);
    Object fields;
    Ref<ICoreWebView2HttpRequestHeaders> headers;
    Ref<ICoreWebView2HttpHeadersCollectionIterator> each;
    BOOL more = FALSE;
    if (SUCCEEDED(request->get_Headers(headers.out())) && SUCCEEDED(headers->GetIterator(each.out())))
        for (each->get_HasCurrentHeader(&more); more; each->MoveNext(&more)) {
            LPWSTR name = nullptr, value = nullptr;
            if (FAILED(each->GetCurrentHeader(&name, &value))) break;
            fields.add(narrow(name).c_str(), narrow(value));
            CoTaskMemFree(name);
            CoTaskMemFree(value);
        }
    // The body may have zeros in it: it is there while this is told, in full length.
    int64_t const size = int64_t(body.size());
    auto const environment = page->place->environment;
    int64_t const number = wait([args, later, environment](Answer const &answer) {
        Ref<IStream> bytes(SHCreateMemStream(reinterpret_cast<BYTE const *>(answer.body.data()), UINT(answer.body.size())), true);
        Ref<ICoreWebView2WebResourceResponse> response;
        if (SUCCEEDED(environment->CreateWebResourceResponse(bytes.it, answer.status, answer.status < 400 ? L"OK" : L"Error" /* without words the page waits for ever */, wide(answer.headers.c_str()).c_str(), response.out()))) args->put_Response(response.it);
        later->Complete();
    });
    ear(page->id, "own", Object().add("url", url).add("method", text([&](LPWSTR *out) { return request->get_Method(out); })).add("headers", fields.end()).end().c_str(), body.c_str(), size, number);
}

/// `menu`: a link's menu opens. a: the link. Answer: the titles of the app's entries, one in a line, before the engine's own. `chosen`: number.
void menu(PageRef const &page, ICoreWebView2ContextMenuRequestedEventArgs *given) {
    Ref<ICoreWebView2ContextMenuRequestedEventArgs> args(given);
    Ref<ICoreWebView2ContextMenuTarget> target;
    Ref<ICoreWebView2Deferral> later;
    BOOL is_link = FALSE;
    if (FAILED(args->get_ContextMenuTarget(target.out())) || FAILED(target->get_HasLinkUri(&is_link)) || !is_link || FAILED(args->GetDeferral(later.out()))) return;
    page->tell("menu", text([&](LPWSTR *out) { return target->get_LinkUri(out); }), "", 0, wait([page, args, later](Answer const &answer) {
        Ref<ICoreWebView2ContextMenuItemCollection> items;
        auto const environment = AS(page->place->environment, ICoreWebView2Environment9);
        if (!answer.text.empty() && environment && SUCCEEDED(args->get_MenuItems(items.out()))) {
            UINT32 at = 0;
            std::string rest = answer.text + "\n";
            for (size_t end; (end = rest.find('\n')) != std::string::npos; rest.erase(0, end + 1)) {
                Ref<ICoreWebView2ContextMenuItem> item;
                if (FAILED(environment->CreateContextMenuItem(wide(rest.substr(0, end).c_str()).c_str(), nullptr, COREWEBVIEW2_CONTEXT_MENU_ITEM_KIND_COMMAND, item.out()))) continue;
                EventRegistrationToken token;
                int64_t const number = at;
                item->add_CustomItemSelected(Ref<ICoreWebView2CustomItemSelectedEventHandler>(new Handler<ICoreWebView2CustomItemSelectedEventHandler, ICoreWebView2ContextMenuItem *, IUnknown *>(IID_ICoreWebView2CustomItemSelectedEventHandler, [page, number](ICoreWebView2ContextMenuItem *, IUnknown *) { page->tell("chosen", "", "", number); }), true).it, &token);
                items->InsertValueAtIndex(at++, item.it);
            }
            Ref<ICoreWebView2ContextMenuItem> line;
            if (at && SUCCEEDED(environment->CreateContextMenuItem(L"", nullptr, COREWEBVIEW2_CONTEXT_MENU_ITEM_KIND_SEPARATOR, line.out()))) items->InsertValueAtIndex(at, line.it);
        }
        later->Complete();
    }));
}

void hear(PageRef const &page) {
    ICoreWebView2 *const web = page->web.it;
    EventRegistrationToken token;
    std::weak_ptr<Page> const weak = page;
    // `elsewhere`: a page or a frame (b: "frame") goes to an address that is no page's; the engine does not go there. number: the user did it.
    auto const starts = [weak](bool is_frame) {
        return [weak, is_frame](ICoreWebView2 *, ICoreWebView2NavigationStartingEventArgs *args) {
            auto const page = weak.lock();
            std::string const url = text([&](LPWSTR *out) { return args->get_Uri(out); });
            if (!page || is_page(*page, url)) return;
            BOOL by_user = FALSE;
            args->get_IsUserInitiated(&by_user);
            args->put_Cancel(TRUE);
            page->tell("elsewhere", url, is_frame ? "frame" : "", by_user);
        };
    };
    web->add_NavigationStarting(EVENT(ICoreWebView2NavigationStartingEventHandler, ICoreWebView2NavigationStartingEventArgs, starts(false)), &token);
    web->add_FrameNavigationStarting(EVENT(ICoreWebView2NavigationStartingEventHandler, ICoreWebView2NavigationStartingEventArgs, starts(true)), &token);
    // `completed`: number: why not, or -1.
    web->add_NavigationCompleted(EVENT(ICoreWebView2NavigationCompletedEventHandler, ICoreWebView2NavigationCompletedEventArgs, ([weak](ICoreWebView2 *, ICoreWebView2NavigationCompletedEventArgs *args) {
        BOOL good = FALSE;
        COREWEBVIEW2_WEB_ERROR_STATUS status = COREWEBVIEW2_WEB_ERROR_STATUS_UNKNOWN;
        args->get_IsSuccess(&good);
        args->get_WebErrorStatus(&status);
        if (auto const page = weak.lock()) page->tell("completed", "", "", good ? -1 : int(status));
    })), &token);
    // `url`: a
    web->add_SourceChanged(EVENT(ICoreWebView2SourceChangedEventHandler, ICoreWebView2SourceChangedEventArgs, ([weak](ICoreWebView2 *web, ICoreWebView2SourceChangedEventArgs *) {
        if (auto const page = weak.lock()) page->tell("url", text([&](LPWSTR *out) { return web->get_Source(out); }));
    })), &token);
    // `title`: a; `history`: number: 1: back, 2: forward
    web->add_DocumentTitleChanged(EVENT(ICoreWebView2DocumentTitleChangedEventHandler, IUnknown, ([weak](ICoreWebView2 *web, IUnknown *) {
        if (auto const page = weak.lock()) page->tell("title", text([&](LPWSTR *out) { return web->get_DocumentTitle(out); }));
    })), &token);
    web->add_HistoryChanged(EVENT(ICoreWebView2HistoryChangedEventHandler, IUnknown, ([weak](ICoreWebView2 *web, IUnknown *) {
        BOOL back = FALSE, forward = FALSE;
        web->get_CanGoBack(&back);
        web->get_CanGoForward(&forward);
        if (auto const page = weak.lock()) page->tell("history", "", "", (back ? 1 : 0) | (forward ? 2 : 0));
    })), &token);
    // `window`: a: where to; number: the user did it. Answer: the new window's page (number), or none.
    web->add_NewWindowRequested(EVENT(ICoreWebView2NewWindowRequestedEventHandler, ICoreWebView2NewWindowRequestedEventArgs, ([weak](ICoreWebView2 *, ICoreWebView2NewWindowRequestedEventArgs *given) {
        Ref<ICoreWebView2NewWindowRequestedEventArgs> args(given);
        Ref<ICoreWebView2Deferral> later;
        auto const page = weak.lock();
        args->put_Handled(TRUE);
        if (!page || FAILED(args->GetDeferral(later.out()))) return;
        BOOL by_user = FALSE;
        args->get_IsUserInitiated(&by_user);
        page->tell("window", text([&](LPWSTR *out) { return args->get_Uri(out); }), "", by_user, wait([args, later](Answer const &answer) {
            auto const found = pages.find(answer.number);
            if (answer.yes && found != pages.end() && found->second->web) args->put_NewWindow(found->second->web.it);
            later->Complete();
        }));
    })), &token);
    // `closes`: window.close()
    web->add_WindowCloseRequested(EVENT(ICoreWebView2WindowCloseRequestedEventHandler, IUnknown, ([weak](ICoreWebView2 *, IUnknown *) {
        if (auto const page = weak.lock()) page->tell("closes");
    })), &token);
    // `says`: a: the words, b: the frame's address; number: 0: alert, 1: confirm, 2: prompt, 3: beforeunload. Answer: yes or no.
    web->add_ScriptDialogOpening(EVENT(ICoreWebView2ScriptDialogOpeningEventHandler, ICoreWebView2ScriptDialogOpeningEventArgs, ([weak](ICoreWebView2 *, ICoreWebView2ScriptDialogOpeningEventArgs *given) {
        Ref<ICoreWebView2ScriptDialogOpeningEventArgs> args(given);
        Ref<ICoreWebView2Deferral> later;
        COREWEBVIEW2_SCRIPT_DIALOG_KIND kind = COREWEBVIEW2_SCRIPT_DIALOG_KIND_ALERT;
        args->get_Kind(&kind);
        if (kind == COREWEBVIEW2_SCRIPT_DIALOG_KIND_BEFOREUNLOAD) return void(args->Accept());
        auto const page = weak.lock();
        if (!page || FAILED(args->GetDeferral(later.out()))) return;
        page->tell("says", text([&](LPWSTR *out) { return args->get_Message(out); }), text([&](LPWSTR *out) { return args->get_Uri(out); }), int(kind), wait([args, later](Answer const &answer) {
            if (answer.yes) args->Accept();
            later->Complete();
        }));
    })), &token);
    // Nothing on a page gets the camera, the place on the map and the like. About each download the app is asked anyway.
    web->add_PermissionRequested(EVENT(ICoreWebView2PermissionRequestedEventHandler, ICoreWebView2PermissionRequestedEventArgs, ([](ICoreWebView2 *, ICoreWebView2PermissionRequestedEventArgs *args) { 
        COREWEBVIEW2_PERMISSION_KIND kind = COREWEBVIEW2_PERMISSION_KIND_UNKNOWN_PERMISSION;
        args->get_PermissionKind(&kind);
        args->put_State(kind == COREWEBVIEW2_PERMISSION_KIND_MULTIPLE_AUTOMATIC_DOWNLOADS ? COREWEBVIEW2_PERMISSION_STATE_ALLOW : COREWEBVIEW2_PERMISSION_STATE_DENY);
    })), &token);
    // `died`: number: which process
    web->add_ProcessFailed(EVENT(ICoreWebView2ProcessFailedEventHandler, ICoreWebView2ProcessFailedEventArgs, ([weak](ICoreWebView2 *, ICoreWebView2ProcessFailedEventArgs *args) {
        COREWEBVIEW2_PROCESS_FAILED_KIND kind = COREWEBVIEW2_PROCESS_FAILED_KIND_UNKNOWN_PROCESS_EXITED;
        args->get_ProcessFailedKind(&kind);
        if (auto const page = weak.lock()) page->tell("died", "", "", int(kind));
    })), &token);
    web->add_WebResourceRequested(EVENT(ICoreWebView2WebResourceRequestedEventHandler, ICoreWebView2WebResourceRequestedEventArgs, ([weak](ICoreWebView2 *, ICoreWebView2WebResourceRequestedEventArgs *args) {
        if (auto const page = weak.lock()) own(page, args);
    })), &token);
    for (std::wstring const &scheme : page->place->schemes) web->AddWebResourceRequestedFilter((scheme + L"://*").c_str(), COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL);
    if (auto const web4 = AS(page->web, ICoreWebView2_4))
        web4->add_DownloadStarting(EVENT(ICoreWebView2DownloadStartingEventHandler, ICoreWebView2DownloadStartingEventArgs, ([weak](ICoreWebView2 *, ICoreWebView2DownloadStartingEventArgs *args) {
            if (auto const page = weak.lock()) began(page, args); else args->put_Cancel(TRUE);
        })), &token);
    // `login`: a: who asks, b: how. Answer: the name (text up to the first line's end) and the password, or none.
    if (auto const web10 = AS(page->web, ICoreWebView2_10))
        web10->add_BasicAuthenticationRequested(EVENT(ICoreWebView2BasicAuthenticationRequestedEventHandler, ICoreWebView2BasicAuthenticationRequestedEventArgs, ([weak](ICoreWebView2 *, ICoreWebView2BasicAuthenticationRequestedEventArgs *given) {
            Ref<ICoreWebView2BasicAuthenticationRequestedEventArgs> args(given);
            Ref<ICoreWebView2Deferral> later;
            auto const page = weak.lock();
            if (!page || FAILED(args->GetDeferral(later.out()))) return void(args->put_Cancel(TRUE));
            page->tell("login", text([&](LPWSTR *out) { return args->get_Uri(out); }), text([&](LPWSTR *out) { return args->get_Challenge(out); }), 0, wait([args, later](Answer const &answer) {
                Ref<ICoreWebView2BasicAuthenticationResponse> response;
                if (answer.yes && SUCCEEDED(args->get_Response(response.out()))) {
                    size_t const end = answer.text.find('\n');
                    response->put_UserName(wide(answer.text.substr(0, end).c_str()).c_str());
                    response->put_Password(wide(answer.text.substr(end + 1).c_str()).c_str());
                } else args->put_Cancel(TRUE);
                later->Complete();
            }));
        })), &token);
    if (auto const web11 = AS(page->web, ICoreWebView2_11))
        web11->add_ContextMenuRequested(EVENT(ICoreWebView2ContextMenuRequestedEventHandler, ICoreWebView2ContextMenuRequestedEventArgs, ([weak](ICoreWebView2 *, ICoreWebView2ContextMenuRequestedEventArgs *args) {
            if (auto const page = weak.lock()) menu(page, args);
        })), &token);
    // `certificate`: a: the address, b: the certificate (PEM); number: what is wrong. Answer: go on (yes), or not.
    if (auto const web14 = AS(page->web, ICoreWebView2_14))
        web14->add_ServerCertificateErrorDetected(EVENT(ICoreWebView2ServerCertificateErrorDetectedEventHandler, ICoreWebView2ServerCertificateErrorDetectedEventArgs, ([weak](ICoreWebView2 *, ICoreWebView2ServerCertificateErrorDetectedEventArgs *given) {
            Ref<ICoreWebView2ServerCertificateErrorDetectedEventArgs> args(given);
            Ref<ICoreWebView2Certificate> certificate;
            Ref<ICoreWebView2Deferral> later;
            auto const page = weak.lock();
            args->put_Action(COREWEBVIEW2_SERVER_CERTIFICATE_ERROR_ACTION_CANCEL);
            if (!page || FAILED(args->get_ServerCertificate(certificate.out())) || FAILED(args->GetDeferral(later.out()))) return;
            COREWEBVIEW2_WEB_ERROR_STATUS status = COREWEBVIEW2_WEB_ERROR_STATUS_UNKNOWN;
            args->get_ErrorStatus(&status);
            page->tell("certificate", text([&](LPWSTR *out) { return args->get_RequestUri(out); }), text([&](LPWSTR *out) { return certificate->ToPemEncoding(out); }), int(status), wait([args, later](Answer const &answer) {
                if (answer.yes) args->put_Action(COREWEBVIEW2_SERVER_CERTIFICATE_ERROR_ACTION_ALWAYS_ALLOW);
                later->Complete();
            }));
        })), &token);
}

// MARK: On screen

/// The window it is in.
HWND window_of(Page const &page, bool &is_seen) {
    auto const found = frames.find(page.id);
    is_seen = found != frames.end();
    return is_seen ? found->second : page.home;
}

/// As large as the window it is in.
void lay_out(Page &page) {
    if (!page.controller) return;
    bool is_seen;
    HWND const window = window_of(page, is_seen);
    RECT room;
    GetClientRect(window, &room);
    // While nobody sees it, it is laid out in its own pixels.
    if (auto const more = AS(page.controller, ICoreWebView2Controller3)) more->put_RasterizationScale(is_seen ? GetDpiForWindow(window) / 96.0 : 1);
    page.controller->put_Bounds(room);
}

void move_in(Page &page) {
    if (!page.controller) return;
    bool is_seen;
    HWND const window = window_of(page, is_seen);
    page.controller->put_ParentWindow(window);
    if (page.composition) {
        page.target = Ref<IDCompositionTarget>();
        if (SUCCEEDED(composer->CreateTargetForHwnd(window, TRUE, page.target.out()))) page.target->SetRoot(page.visual.it);
        composer->Commit();
    }
    lay_out(page);
}

struct Button { UINT down, up; int key, other; WPARAM mask; };
/// `other`: the key it is for the hardware when the user has exchanged left and right.
Button const buttons[] = {{WM_LBUTTONDOWN, WM_LBUTTONUP, VK_LBUTTON, VK_RBUTTON, MK_LBUTTON}, {WM_RBUTTONDOWN, WM_RBUTTONUP, VK_RBUTTON, VK_LBUTTON, MK_RBUTTON}, {WM_MBUTTONDOWN, WM_MBUTTONUP, VK_MBUTTON, VK_MBUTTON, MK_MBUTTON}};

LRESULT CALLBACK shows(HWND window, UINT message, WPARAM a, LPARAM b) {
    auto const found = pages.find(GetWindowLongPtrW(window, GWLP_USERDATA));
    Page *const page = found != pages.end() ? found->second.get() : nullptr;
    if (!page || !page->controller) return DefWindowProcW(window, message, a, b);
    switch (message) {
    case WM_SIZE:
    case WM_DPICHANGED_AFTERPARENT: lay_out(*page); return 0;
    case WM_WINDOWPOSCHANGED: page->controller->NotifyParentWindowPositionChanged(); break;
    case WM_SETFOCUS: page->controller->MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC); return 0;
    case WM_ERASEBKGND: return 1;
    case WM_TIMER:
        // The system says nothing of a button that is let go while the page, in another process, takes the keyboard. The page would go on dragging.
        for (Button const &button : buttons) if (page->held & button.mask && GetAsyncKeyState(GetSystemMetrics(SM_SWAPBUTTON) ? button.other : button.key) >= 0) {
            POINT at;
            GetCursorPos(&at);
            ScreenToClient(window, &at);
            SendMessageW(window, button.up, page->held & ~button.mask, MAKELPARAM(at.x, at.y));
        }
        return 0;
    case WM_SETCURSOR:
        if (HCURSOR cursor = nullptr; page->composition && LOWORD(b) == HTCLIENT && SUCCEEDED(page->composition->get_Cursor(&cursor))) return SetCursor(cursor), TRUE;
        break;
    }
    if (page->composition && ((message >= WM_MOUSEFIRST && message <= WM_MOUSELAST) || message == WM_MOUSELEAVE)) {
        POINT at = {GET_X_LPARAM(b), GET_Y_LPARAM(b)};
        UINT32 data = 0;
        if (message == WM_MOUSEWHEEL || message == WM_MOUSEHWHEEL) {
            ScreenToClient(window, &at);
            data = static_cast<UINT32>(GET_WHEEL_DELTA_WPARAM(a));
        } else if (message == WM_XBUTTONDOWN || message == WM_XBUTTONUP || message == WM_XBUTTONDBLCLK) data = GET_XBUTTON_WPARAM(a);
        if (message == WM_MOUSELEAVE) (at = {0, 0}, page->isOver = false);
        if (message == WM_MOUSEMOVE && !page->isOver && !InSendMessage()) {
            TRACKMOUSEEVENT leaves = {sizeof leaves, TME_LEAVE, window, 0};
            page->isOver = TrackMouseEvent(&leaves);
        }
        for (Button const &button : buttons) {
            if (message == button.down) {
                page->held |= button.mask;
                SetTimer(window, 1, 50, nullptr);
                // It may be let go beside the page. (What the screens' library hands on comes from its thread, which hears of that itself.)
                if (!InSendMessage()) SetCapture(window);
                page->controller->MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
            } else if (message == button.up) {
                // The page knows it already.
                if (!(page->held & button.mask)) return 0;
                page->held &= ~button.mask;
                if (page->held) continue;
                KillTimer(window, 1);
                if (GetCapture() == window) ReleaseCapture();
            }
        }
        page->composition->SendMouseInput(static_cast<COREWEBVIEW2_MOUSE_EVENT_KIND>(message), static_cast<COREWEBVIEW2_MOUSE_EVENT_VIRTUAL_KEYS>(message == WM_MOUSELEAVE ? 0 : GET_KEYSTATE_WPARAM(a)), data, at);
        return 0;
    }
    return DefWindowProcW(window, message, a, b);
}

// MARK: Beginning and end

void failed(PageRef const &page, char const *where, HRESULT result) {
    char code[64];
    std::snprintf(code, sizeof code, "%s 0x%08lx", where, static_cast<unsigned long>(result));
    page->tell("failed", code);
}

void made(PageRef const &page, std::wstring const &agent, std::wstring const &suffix, bool inspectable) {
    page->place->runs = true;
    if (page->isClosed) return void(page->controller->Close());
    Ref<ICoreWebView2> web;
    if (HRESULT const result = page->controller->get_CoreWebView2(web.out()); FAILED(result)) return failed(page, "web", result);
    if (auto const more = AS(page->controller, ICoreWebView2Controller3)) more->put_ShouldDetectMonitorScaleChanges(FALSE);
    EventRegistrationToken token;
    std::weak_ptr<Page> const weak = page;
    // `cursor`: number: the system's one for where the mouse is (IDC_...), or 0: another.
    if (page->composition) page->composition->add_CursorChanged(Ref<ICoreWebView2CursorChangedEventHandler>(new Handler<ICoreWebView2CursorChangedEventHandler, ICoreWebView2CompositionController *, IUnknown *>(IID_ICoreWebView2CursorChangedEventHandler, [weak](ICoreWebView2CompositionController *it, IUnknown *) {
        UINT32 which = 0;
        it->get_SystemCursorId(&which);
        if (auto const page = weak.lock()) page->tell("cursor", "", "", which);
    }), true).it, &token);
    // `key`: a: one that the window it is in has a use for. The engine does the others.
    page->controller->add_AcceleratorKeyPressed(Ref<ICoreWebView2AcceleratorKeyPressedEventHandler>(new Handler<ICoreWebView2AcceleratorKeyPressedEventHandler, ICoreWebView2Controller *, ICoreWebView2AcceleratorKeyPressedEventArgs *>(IID_ICoreWebView2AcceleratorKeyPressedEventHandler, [weak](ICoreWebView2Controller *, ICoreWebView2AcceleratorKeyPressedEventArgs *args) {
        COREWEBVIEW2_KEY_EVENT_KIND kind = COREWEBVIEW2_KEY_EVENT_KIND_KEY_UP;
        UINT key = 0;
        args->get_KeyEventKind(&kind);
        args->get_VirtualKey(&key);
        if (kind != COREWEBVIEW2_KEY_EVENT_KIND_KEY_DOWN || GetKeyState(VK_CONTROL) >= 0 || GetKeyState(VK_MENU) < 0) return;
        char const *const name = key == 'T' ? "newTab" : key == 'W' ? "closeTab" : key == VK_TAB ? (GetKeyState(VK_SHIFT) < 0 ? "tabBefore" : "tabAfter") : nullptr;
        if (!name) return;
        args->put_Handled(TRUE);
        // Once for each time it is pressed, however long it is held.
        COREWEBVIEW2_PHYSICAL_KEY_STATUS is = {};
        args->get_PhysicalKeyStatus(&is);
        if (is.WasKeyDown) return;
        if (auto const page = weak.lock()) page->tell("key", name);
    }), true).it, &token);
    // `focused`: the keys are the page's now, whatever had them in its window.
    auto const focus = [weak](bool has) {
        return Ref<ICoreWebView2FocusChangedEventHandler>(new Handler<ICoreWebView2FocusChangedEventHandler, ICoreWebView2Controller *, IUnknown *>(IID_ICoreWebView2FocusChangedEventHandler, [weak, has](ICoreWebView2Controller *, IUnknown *) {
            auto const page = weak.lock();
            if (!page) return;
            page->hasKeys = has;
            // The user went to another window: when they come back, Windows gives the focus to the window around the page.
            bool is_seen;
            if (!has && GetForegroundWindow() != GetAncestor(window_of(*page, is_seen), GA_ROOT)) page->isOwedKeys = true;
            if (!has) return;
            page->isOwedKeys = false;
            page->tell("focused");
        }), true);
    };
    page->controller->add_GotFocus(focus(true).it, &token);
    page->controller->add_LostFocus(focus(false).it, &token);
    if (page->composition) {
        composer->CreateVisual(page->visual.out());
        page->composition->put_RootVisualTarget(page->visual.it);
    }
    move_in(*page);
    Ref<ICoreWebView2Settings> settings;
    std::string is = "";
    if (SUCCEEDED(web->get_Settings(settings.out()))) {
        settings->put_AreDefaultScriptDialogsEnabled(FALSE);
        settings->put_IsStatusBarEnabled(FALSE);
        settings->put_AreHostObjectsAllowed(FALSE);
        settings->put_IsWebMessageEnabled(FALSE);
        settings->put_IsBuiltInErrorPageEnabled(FALSE);
        settings->put_AreDevToolsEnabled(inspectable);
        // Nor does the engine keep what the user types.
        if (auto const more = AS(settings, ICoreWebView2Settings4)) more->put_IsGeneralAutofillEnabled(FALSE);
        if (auto const more = AS(settings, ICoreWebView2Settings2)) {
            LPWSTR given = nullptr;
            if (!agent.empty()) more->put_UserAgent(agent.c_str());
            else if (!suffix.empty() && SUCCEEDED(more->get_UserAgent(&given)) && given) {
                more->put_UserAgent((std::wstring(given) + L" " + suffix).c_str());
                CoTaskMemFree(given);
            }
            is = text([&](LPWSTR *out) { return more->get_UserAgent(out); });
        }
    }
    page->web = web;
    hear(page);
    // `ready`: a: its User-Agent
    page->tell("ready", is);
    auto const waiting = std::move(page->waiting);
    page->waiting.clear();
    for (auto const &task : waiting) task();
}

void open(PageRef const &page, std::wstring agent, std::wstring suffix, bool inspectable) {
    if (page->isClosed) return;
    if (FAILED(page->place->failure)) return failed(page, "environment", page->place->failure);
    HRESULT result = E_NOINTERFACE;
    auto const environment = page->place->environment;
    if (!composer) {
        result = environment->CreateCoreWebView2Controller(page->home, Ref<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler>(new Handler<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler, HRESULT, ICoreWebView2Controller *>(IID_ICoreWebView2CreateCoreWebView2ControllerCompletedHandler, [=](HRESULT result, ICoreWebView2Controller *controller) {
            if (FAILED(result) || !controller) return failed(page, "controller", result);
            page->controller = Ref<ICoreWebView2Controller>(controller);
            made(page, agent, suffix, inspectable);
        }), true).it);
    } else if (auto const more = AS(environment, ICoreWebView2Environment3)) {
        result = more->CreateCoreWebView2CompositionController(page->home, Ref<ICoreWebView2CreateCoreWebView2CompositionControllerCompletedHandler>(new Handler<ICoreWebView2CreateCoreWebView2CompositionControllerCompletedHandler, HRESULT, ICoreWebView2CompositionController *>(IID_ICoreWebView2CreateCoreWebView2CompositionControllerCompletedHandler, [=](HRESULT result, ICoreWebView2CompositionController *composition) {
            if (FAILED(result) || !composition) return failed(page, "controller", result);
            page->composition = Ref<ICoreWebView2CompositionController>(composition);
            page->controller = AS(page->composition, ICoreWebView2Controller);
            made(page, agent, suffix, inspectable);
        }), true).it);
    }
    if (FAILED(result)) failed(page, "controller", result);
}

HWND make_home(int width, int height) {
    // On no screen, and in no list of windows; but not hidden, or the engine would let the page sleep.
    return CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, L"IndiumWebHome", L"", WS_POPUP | WS_VISIBLE | WS_CLIPCHILDREN, -32000, -32000, width, height, nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
}

void ended(int64_t place) {
    // Not now: this may be the last that holds what is being called.
    run([=] {
        places.erase(place);
        ear(place, "placeEnded", "", "", 0, 0);
    });
}

DWORD WINAPI live(LPVOID ready) {
    CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    // As the windows of the screens: ours go into them.
    SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    if (HMODULE const library = LoadLibraryExW(L"dcomp.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32))
        if (auto const make = reinterpret_cast<HRESULT(STDAPICALLTYPE *)(IUnknown *, REFIID, void **)>(reinterpret_cast<void *>(GetProcAddress(library, "DCompositionCreateDevice2"))))
            if (FAILED(make(nullptr, __uuidof(IDCompositionDesktopDevice), reinterpret_cast<void **>(&composer)))) composer = nullptr;
    WNDCLASSW kind = {};
    kind.hInstance = GetModuleHandleW(nullptr);
    kind.lpfnWndProc = rings;
    kind.lpszClassName = L"IndiumWebBell";
    RegisterClassW(&kind);
    kind.lpfnWndProc = DefWindowProcW;
    kind.lpszClassName = L"IndiumWebHome";
    RegisterClassW(&kind);
    kind.lpfnWndProc = shows;
    kind.lpszClassName = L"IndiumWebView";
    kind.hCursor = LoadCursorW(nullptr, MAKEINTRESOURCEW(32512) /* IDC_ARROW */);
    RegisterClassW(&kind);
    bell = CreateWindowExW(0, L"IndiumWebBell", L"", 0, 0, 0, 0, 0, HWND_MESSAGE, nullptr, kind.hInstance, nullptr);
    SetEvent(static_cast<HANDLE>(ready));
    MSG message;
    while (GetMessageW(&message, nullptr, 0, 0) > 0) {
        TranslateMessage(&message);
        DispatchMessageW(&message);
    }
    return 0;
}

} // namespace

extern "C" {

void indium_web_begin(char const *loader, indium_web_ear hears) {
    ear = hears;
    if (HMODULE const library = LoadLibraryExW(wide(loader).c_str(), nullptr, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32))
        make_environment = reinterpret_cast<decltype(make_environment)>(reinterpret_cast<void *>(GetProcAddress(library, "CreateCoreWebView2EnvironmentWithOptions")));
    HANDLE const ready = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (HANDLE const thread = CreateThread(nullptr, 0, live, ready, 0, nullptr)) {
        SetThreadDescription(thread, L"indium.web");
        CloseHandle(thread);
        WaitForSingleObject(ready, INFINITE);
    }
    CloseHandle(ready);
}

void indium_web_place(int64_t id, char const *folder, char const *arguments, char const *schemes) {
    auto const place = std::make_shared<Place>();
    place->folder = wide(folder);
    place->arguments = wide(arguments);
    std::wstring word;
    for (wchar_t c : wide(schemes) + L" ") {
        if (c != L' ') word += c;
        else if (!word.empty()) place->schemes.push_back(std::exchange(word, L""));
    }
    run([=] {
        places[id] = place;
        // `place`: a: the engine's version, or b: why there is none.
        auto const done = [id, place](HRESULT result, ICoreWebView2Environment *environment) {
            place->failure = environment ? S_OK : FAILED(result) ? result : E_FAIL;
            if (environment) place->environment = Ref<ICoreWebView2Environment>(environment);
            char code[32] = "";
            if (!environment) std::snprintf(code, sizeof code, "0x%08lx", static_cast<unsigned long>(place->failure));
            ear(id, "place", environment ? text([&](LPWSTR *out) { return environment->get_BrowserVersionString(out); }).c_str() : "", code, 0, 0);
            if (auto const more = AS(place->environment, ICoreWebView2Environment5)) {
                EventRegistrationToken token;
                more->add_BrowserProcessExited(Ref<ICoreWebView2BrowserProcessExitedEventHandler>(new Handler<ICoreWebView2BrowserProcessExitedEventHandler, ICoreWebView2Environment *, ICoreWebView2BrowserProcessExitedEventArgs *>(IID_ICoreWebView2BrowserProcessExitedEventHandler, [id, place](ICoreWebView2Environment *, ICoreWebView2BrowserProcessExitedEventArgs *) {
                    place->runs = false;
                    if (place->ends) ended(id);
                }), true).it, &token);
            }
            auto const waiting = std::move(place->waiting);
            place->waiting.clear();
            for (auto const &task : waiting) task();
        };
        if (!make_environment) return done(HRESULT_FROM_WIN32(ERROR_MOD_NOT_FOUND), nullptr);
        Ref<ICoreWebView2EnvironmentOptions> options(new Options(place->arguments, place->schemes), true);
        HRESULT const result = make_environment(nullptr, place->folder.c_str(), options.it, Ref<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler>(new Handler<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler, HRESULT, ICoreWebView2Environment *>(IID_ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler, done), true).it);
        if (FAILED(result)) done(result, nullptr);
    });
}

void indium_web_place_end(int64_t id) {
    run([=] {
        auto const found = places.find(id);
        if (found == places.end()) return;
        found->second->ends = true;
        if (!found->second->runs) ended(id);
    });
}

void indium_web_page(int64_t id, int64_t place, char const *agent, char const *suffix, int inspectable, int width, int height) {
    std::wstring const own_agent = wide(agent), more = wide(suffix);
    run([=] {
        auto const found = places.find(place);
        if (found == places.end()) return;
        auto const page = std::make_shared<Page>();
        page->id = id;
        page->place = found->second;
        page->home = make_home(width > 0 ? width : 1280, height > 0 ? height : 800);
        pages[id] = page;
        auto const begin = [=] { open(page, own_agent, more, inspectable != 0); };
        if (page->place->environment || FAILED(page->place->failure)) begin();
        else page->place->waiting.push_back(begin);
    });
}

void indium_web_page_end(int64_t id) {
    run([=] {
        auto const found = pages.find(id);
        if (found == pages.end()) return;
        PageRef const page = found->second;
        pages.erase(found);
        page->isClosed = true;
        page->waiting.clear();
        if (page->controller) page->controller->Close();
        DestroyWindow(page->home);
    });
}

void indium_web_call(int64_t page, char const *session, char const *method, char const *parameters, int64_t number) {
    std::string const to = session, what = method, with_these = parameters;
    with(page, [=](Page &page) { call(page, to, what, with_these, number); });
}

void indium_web_listen(int64_t page, char const *event) {
    std::string const name = event;
    with(page, [=](Page &page) {
        Ref<ICoreWebView2DevToolsProtocolEventReceiver> receiver;
        if (FAILED(page.web->GetDevToolsProtocolEventReceiver(wide(name.c_str()).c_str(), receiver.out()))) return;
        int64_t const id = page.id;
        std::string const what = "event " + name;
        EventRegistrationToken token;
        // a: the session, b: what came with it
        receiver->add_DevToolsProtocolEventReceived(EVENT(ICoreWebView2DevToolsProtocolEventReceivedEventHandler, ICoreWebView2DevToolsProtocolEventReceivedEventArgs, ([id, what](ICoreWebView2 *, ICoreWebView2DevToolsProtocolEventReceivedEventArgs *args) {
            std::string session;
            if (auto const more = Ref<ICoreWebView2DevToolsProtocolEventReceivedEventArgs>(args).as<ICoreWebView2DevToolsProtocolEventReceivedEventArgs2>(IID_ICoreWebView2DevToolsProtocolEventReceivedEventArgs2))
                session = text([&](LPWSTR *out) { return more->get_SessionId(out); });
            ear(id, what.c_str(), session.c_str(), text([&](LPWSTR *out) { return args->get_ParameterObjectAsJson(out); }).c_str(), 0, 0);
        })), &token);
    });
}

void indium_web_load(int64_t page, char const *url, char const *method, char const *headers, void const *body, size_t size) {
    std::wstring const to = wide(url), how = wide(method), fields = wide(headers);
    std::string const bytes(static_cast<char const *>(body ? body : ""), body ? size : 0);
    with(page, [=](Page &page) {
        HRESULT result = E_NOTIMPL;
        if (how == L"GET" && fields.empty()) result = page.web->Navigate(to.c_str());
        else if (auto const environment = AS(page.place->environment, ICoreWebView2Environment2)) {
            Ref<IStream> stream(bytes.empty() ? nullptr : SHCreateMemStream(reinterpret_cast<BYTE const *>(bytes.data()), UINT(bytes.size())), true);
            Ref<ICoreWebView2WebResourceRequest> request;
            auto const web = AS(page.web, ICoreWebView2_2);
            result = environment->CreateWebResourceRequest(to.c_str(), how.c_str(), stream.it, fields.c_str(), request.out());
            if (SUCCEEDED(result) && web) result = web->NavigateWithWebResourceRequest(request.it);
        }
        // `unloadable`: a: the address
        if (FAILED(result)) page.tell("unloadable", narrow(to.c_str()));
    });
}

void indium_web_do(int64_t page, char const *what, int64_t number) {
    std::string const action = what;
    with(page, [=](Page &page) {
        if (action == "back") page.web->GoBack();
        else if (action == "forward") page.web->GoForward();
        else if (action == "reload") page.web->Reload();
        else if (action == "stop") page.web->Stop();
        else if (action == "focus") page.controller->MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
        else if (action == "keys") {
            // The engine keeps the system's focus when the window around it is clicked: what is typed there would go to the site. So the window takes
            // it, and gives it back. (Not one that another program has. The two threads share their input, as one's window is in the other's.)
            bool is_seen;
            HWND const window = GetAncestor(window_of(page, is_seen), GA_ROOT);
            bool const is_front = is_seen && GetForegroundWindow() == window;
            if (number == 0 && page.hasKeys) {
                page.isOwedKeys = true;
                if (is_front) SetFocus(window);
            } else if (number != 0 && page.isOwedKeys && is_front) page.controller->MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
        }
        else if (action == "tools") page.web->OpenDevToolsWindow();
        else if (action == "mute") {
            if (auto const web = AS(page.web, ICoreWebView2_8)) web->put_IsMuted(TRUE);
        }
        else if (action == "clear") {
            int64_t const id = page.id;
            Ref<ICoreWebView2Profile> profile;
            auto const web = AS(page.web, ICoreWebView2_13);
            auto const done = Ref<ICoreWebView2ClearBrowsingDataCompletedHandler>(new Handler<ICoreWebView2ClearBrowsingDataCompletedHandler, HRESULT>(IID_ICoreWebView2ClearBrowsingDataCompletedHandler, [=](HRESULT) { ear(id, "cleared", "", "", number, 0); }), true);
            Ref<ICoreWebView2Profile2> more;
            if (web && SUCCEEDED(web->get_Profile(profile.out()))) more = AS(profile, ICoreWebView2Profile2);
            if (!more || FAILED(more->ClearBrowsingDataAll(done.it))) done->Invoke(E_FAIL);
        }
    });
}

void *indium_web_view(int64_t id) {
    HWND window = nullptr;
    run_and_wait([&] {
        if (auto const known = frames.find(id); known != frames.end()) return void(window = known->second);
        // Not a child yet: whoever puts it in its place makes it one.
        window = CreateWindowExW(WS_EX_NOACTIVATE, L"IndiumWebView", L"", WS_POPUP | WS_CLIPCHILDREN, 0, 0, 1, 1, nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
        if (!window) return;
        SetWindowLongPtrW(window, GWLP_USERDATA, static_cast<LONG_PTR>(id));
        frames[id] = window;
        if (auto const page = pages.find(id); page != pages.end()) move_in(*page->second);
    });
    return window;
}

void indium_web_view_left(int64_t id) {
    run_and_wait([&] {
        auto const known = frames.find(id);
        if (known == frames.end()) return;
        HWND const window = known->second;
        frames.erase(known);
        if (auto const page = pages.find(id); page != pages.end()) move_in(*page->second);
        DestroyWindow(window);
    });
}

void indium_web_hide(int64_t page, int width, int height) {
    with(page, [=](Page &page) {
        if (width > 0 && height > 0) SetWindowPos(page.home, nullptr, 0, 0, width, height, SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
        lay_out(page);
    });
}

void indium_web_answer(int64_t wait, int yes, char const *text, int64_t number) {
    Answer answer;
    answer.yes = yes != 0;
    answer.text = text;
    answer.number = number;
    run([=] { answered(wait, answer); });
}

void indium_web_respond(int64_t wait, int status, char const *headers, void const *body, size_t size) {
    Answer answer;
    answer.status = status;
    answer.headers = headers;
    if (body) answer.body.assign(static_cast<char const *>(body), size);
    run([=] { answered(wait, answer); });
}

void indium_web_cancel_download(int64_t download) {
    run([=] {
        auto const found = downloads.find(download);
        if (found != downloads.end()) found->second->Cancel();
    });
}

}
