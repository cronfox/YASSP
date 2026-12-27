#include "explorer.h"

#include <cstring>
#include <memory>
#include <string>
#ifdef _WIN32
#include <windows.h>
#include <shlobj.h>
#include <shlwapi.h>
#include <filesystem>
#else
#include <glib.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

namespace yassp {
namespace {
// A package supplies the title, never a pathname or a desktop-entry key.
std::string launchName(const char *title, size_t count, bool startup) {
    if (startup) return "YASSP-Startup";
    if (count > 1) return "MultiGhostBoot";
    std::string name;
    for (const char *p = title; *p; ++p) {
        const auto c = static_cast<unsigned char>(*p);
        if (name.size() >= 120 && (c & 0xc0) != 0x80) break;
        if (name.empty() && (c == ' ' || c == '.')) continue;
        name += c < ' ' || c == 127 || std::strchr("<>:\"/\\|?*", c) ? '_' : *p;
    }
    name.erase(name.find_last_not_of(" .") + 1);
    return name.empty() ? "YASSP" : name;
}

#ifdef _WIN32
struct ShellLink {
    HRESULT init = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    IShellLinkW *link = nullptr;
    IPersistStream *persist = nullptr;
    PWSTR folder = nullptr;

    ~ShellLink() {
        CoTaskMemFree(folder);
        if (persist) persist->Release();
        if (link) link->Release();
        if (SUCCEEDED(init)) CoUninitialize();
    }
};

bool absolute(const char *path) {
    return path && !std::strpbrk(path, "\"\r\n") && std::filesystem::u8path(path).is_absolute();
}

void appendPath(std::wstring& args, const char *path) {
    const auto value = std::filesystem::u8path(path);
    args += L" \"";
    args += value.native();
    // The closing quote follows the CommandLineToArgvW backslash rule,
    // including for a profile rooted at a drive or UNC volume.
    for (auto it = value.native().rbegin(); it != value.native().rend() && *it == L'\\'; ++it)
        args += L'\\';
    args += L'"';
}

bool createLink(const char *exe, const char *base, const std::string& name,
                const char *const *paths, size_t count, bool startup) {
    std::wstring args = L"--profile";
    appendPath(args, base);
    args += L" --ghost";
    for (size_t i = 0; i < count; ++i) appendPath(args, paths[i]);
    const auto target = std::filesystem::u8path(exe);
    if (args.size() + target.native().size() + 4 > 32767) return false;

    ShellLink shell;
    if (FAILED(shell.init) ||
        FAILED(SHGetKnownFolderPath(startup ? FOLDERID_Startup : FOLDERID_Desktop,
                                    KF_FLAG_CREATE, nullptr, &shell.folder)) ||
        FAILED(CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(&shell.link))) ||
        FAILED(shell.link->SetPath(target.c_str())) ||
        FAILED(shell.link->SetArguments(args.c_str())) ||
        FAILED(shell.link->QueryInterface(IID_PPV_ARGS(&shell.persist)))) return false;

    // Prefix external names so even a device basename (e.g. CON) is safe.
    std::wstring file = shell.folder;
    file += !startup && count == 1 ? L"\\YASSP - " : L"\\";
    file += std::filesystem::u8path(name).native();
    file += L".lnk";
    // IPersistFile::Save would silently replace an unrelated link. Create
    // exclusively and let the shell write its own native format instead.
    IStream *stream = nullptr;
    if (FAILED(SHCreateStreamOnFileEx(file.c_str(), STGM_WRITE | STGM_SHARE_EXCLUSIVE | STGM_FAILIFTHERE,
                                      FILE_ATTRIBUTE_NORMAL, TRUE, nullptr, &stream))) return false;
    const bool saved = SUCCEEDED(shell.persist->Save(stream, TRUE)) && SUCCEEDED(stream->Commit(STGC_DEFAULT));
    stream->Release();
    if (!saved) DeleteFileW(file.c_str());
    return saved;
}
#else
bool absolute(const char *path) {
    return path && *path == '/' && g_utf8_validate(path, -1, nullptr) && !std::strpbrk(path, "\r\n");
}

void appendPath(std::string& exec, const char *path) {
    if (!exec.empty()) exec += ' ';
    exec += '"';
    // Exec has its own quoting and field codes. GKeyFile handles the outer
    // desktop-entry string escaping, including doubling these backslashes.
    for (; *path; ++path) {
        if (std::strchr("\"`$\\", *path)) exec += '\\';
        if (*path == '%') exec += '%';
        exec += *path;
    }
    exec += '"';
}

bool createLink(const char *exe, const char *base, const std::string& name,
                const char *const *paths, size_t count, bool startup) {
    if (std::strchr(exe, '=') || !g_utf8_validate(name.c_str(), -1, nullptr)) return false;
    const char *root = startup ? g_get_user_config_dir() : g_get_user_special_dir(G_USER_DIRECTORY_DESKTOP);
    if (!root || !g_path_is_absolute(root)) return false;
    std::string dir = root;
    if (startup) dir += "/autostart";
    const auto file = dir + "/" + name + ".desktop";
    std::string exec;
    appendPath(exec, exe);
    exec += " --profile";
    appendPath(exec, base);
    exec += " --ghost";
    for (size_t i = 0; i < count; ++i) appendPath(exec, paths[i]);

    std::unique_ptr<GKeyFile, decltype(&g_key_file_free)> entry(g_key_file_new(), g_key_file_free);
    g_key_file_set_string(entry.get(), G_KEY_FILE_DESKTOP_GROUP, "Type", "Application");
    g_key_file_set_string(entry.get(), G_KEY_FILE_DESKTOP_GROUP, "Name", name.c_str());
    g_key_file_set_string(entry.get(), G_KEY_FILE_DESKTOP_GROUP, "Exec", exec.c_str());
    gsize length;
    std::unique_ptr<char, decltype(&g_free)> data(g_key_file_to_data(entry.get(), &length, nullptr), g_free);

    // Don't expose a partial Exec line, follow a destination symlink, or
    // replace another user's entry on a collision.
    std::string temp = dir + "/.yassp-XXXXXX";
    if (!data || g_mkdir_with_parents(dir.c_str(), 0700) != 0) return false;
    const int fd = g_mkstemp_full(temp.data(), O_WRONLY | O_CLOEXEC, 0700);
    if (fd == -1) return false;
    const bool written = write(fd, data.get(), length) == static_cast<ssize_t>(length);
    if (close(fd) == 0 && written &&
        renameat2(AT_FDCWD, temp.c_str(), AT_FDCWD, file.c_str(), RENAME_NOREPLACE) == 0) return true;
    unlink(temp.c_str());
    return false;
}
#endif
} // namespace

int shortcut(const char *exe, const char *base, const char *title,
             const char *const *paths, size_t count, int startup) noexcept {
    try {
        if (!title || !paths || !count || !absolute(exe) || !absolute(base)) return 0;
        for (size_t i = 0; i < count; ++i)
            if (!absolute(paths[i])) return 0;
        return createLink(exe, base, launchName(title, count, startup), paths, count, startup);
    } catch (...) {
        return 0;
    }
}
} // namespace yassp
