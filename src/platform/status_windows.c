// Read-only Windows Update Agent and startup presence adapter. Only the
// disposable status helper initializes COM or contacts the local providers.
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <oleauto.h>
#include <initguid.h>
#include <wbemcli.h>
#include <wuapi.h>
#include <stdint.h>
#include <stdio.h>

typedef struct {
    uint64_t utc;
    uint16_t local[6];
} Stamp;
typedef struct {
    Stamp date;
    uint32_t result, code;
    char title[1024];
} Row;
typedef struct {
    Stamp checked, installed;
    Row rows[8];
    uint64_t sampled_utc;
    uint32_t total, history_available, materia, nekodorif;
} Sample;

static uint64_t ticks(FILETIME file) {
    return ((uint64_t)file.dwHighDateTime << 32) | file.dwLowDateTime;
}

static int stamp(DATE date, Stamp *out) {
    SYSTEMTIME utc, local;
    FILETIME file;
    if (!(date > 0) || !VariantTimeToSystemTime(date, &utc) ||
        !SystemTimeToFileTime(&utc, &file) ||
        !SystemTimeToTzSpecificLocalTime(NULL, &utc, &local)) return 0;
    out->utc = ticks(file);
    out->local[0] = local.wYear;
    out->local[1] = local.wMonth;
    out->local[2] = local.wDay;
    out->local[3] = local.wHour;
    out->local[4] = local.wMinute;
    out->local[5] = local.wSecond;
    return 1;
}

// Older MinGW headers omit IAutomaticUpdates2. Use its public Automation
// properties, including the documented empty VARIANT for a missing date.
static int property(IDispatch *object, WCHAR *name, VARIANT *value) {
    static const IID none = {0};
    DISPID id;
    DISPPARAMS args = {0};
    VariantInit(value);
    return SUCCEEDED(IDispatch_GetIDsOfNames(object, &none, &name, 1, LOCALE_INVARIANT, &id)) &&
           SUCCEEDED(IDispatch_Invoke(object, id, &none, LOCALE_INVARIANT,
                                      DISPATCH_PROPERTYGET, &args, value, NULL, NULL));
}

static void last_success(Sample *sample) {
    static const IID dispatch = {0x00020400, 0, 0, {0xc0, 0, 0, 0, 0, 0, 0, 0x46}};
    IDispatch *updates = NULL;
    if (FAILED(CoCreateInstance(&CLSID_AutomaticUpdates, NULL, CLSCTX_INPROC_SERVER,
                                &dispatch, (void **)&updates))) return;
    VARIANT results, value;
    if (property(updates, L"Results", &results) && V_VT(&results) == VT_DISPATCH && V_DISPATCH(&results)) {
        if (property(V_DISPATCH(&results), L"LastSearchSuccessDate", &value) && V_VT(&value) == VT_DATE)
            stamp(V_DATE(&value), &sample->checked);
        VariantClear(&value);
        if (property(V_DISPATCH(&results), L"LastInstallationSuccessDate", &value) && V_VT(&value) == VT_DATE)
            stamp(V_DATE(&value), &sample->installed);
        VariantClear(&value);
    }
    VariantClear(&results);
    IDispatch_Release(updates);
}

static int history_row(IUpdateHistoryEntry *entry, Row *row) {
    DATE date;
    OperationResultCode result;
    LONG code;
    if (FAILED(IUpdateHistoryEntry_get_Date(entry, &date)) || !stamp(date, &row->date) ||
        FAILED(IUpdateHistoryEntry_get_ResultCode(entry, &result)) ||
        FAILED(IUpdateHistoryEntry_get_HResult(entry, &code))) return 0;
    row->result = (uint32_t)result;
    row->code = (uint32_t)code;
    BSTR title = NULL;
    if (SUCCEEDED(IUpdateHistoryEntry_get_Title(entry, &title)) && title) {
        UINT size = SysStringLen(title);
        if (size > 0 && size < sizeof(row->title)) {
            for (UINT i = 0; i < size; ++i) if (!title[i]) title[i] = L' ';
            int len = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, title, (int)size,
                                          row->title, sizeof(row->title) - 1, NULL, NULL);
            row->title[len] = 0;
        }
    }
    SysFreeString(title);
    return 1;
}

static void history(Sample *sample) {
    IUpdateSession *session = NULL;
    IUpdateSearcher *searcher = NULL;
    IUpdateHistoryEntryCollection *entries = NULL;
    LONG total, count;
    if (FAILED(CoCreateInstance(&CLSID_UpdateSession, NULL, CLSCTX_INPROC_SERVER,
                                &IID_IUpdateSession, (void **)&session))) return;
    // Never call Search, DetectNow, download or installation methods.
    if (FAILED(IUpdateSession_CreateUpdateSearcher(session, &searcher)) ||
        FAILED(IUpdateSearcher_put_Online(searcher, VARIANT_FALSE)) ||
        FAILED(IUpdateSearcher_GetTotalHistoryCount(searcher, &total)) || total < 0) goto done;
    LONG take = total > (LONG)ARRAYSIZE(sample->rows) ? (LONG)ARRAYSIZE(sample->rows) : total;
    if (take) {
        if (FAILED(IUpdateSearcher_QueryHistory(searcher, 0, take, &entries)) ||
            FAILED(IUpdateHistoryEntryCollection_get_Count(entries, &count)) || count != take) goto done;
        for (LONG i = 0; i < take; ++i) {
            IUpdateHistoryEntry *entry = NULL;
            if (FAILED(IUpdateHistoryEntryCollection_get_Item(entries, i, &entry))) goto done;
            int valid = history_row(entry, &sample->rows[i]);
            IUpdateHistoryEntry_Release(entry);
            if (!valid) goto done;
        }
    }
    sample->total = (uint32_t)total;
    sample->history_available = 1;
done:
    if (entries) IUpdateHistoryEntryCollection_Release(entries);
    if (searcher) IUpdateSearcher_Release(searcher);
    IUpdateSession_Release(session);
}

// UKADOC E226 names materia.exe. Ask local WMI only for that basename in
// our logon session. No process handles, paths, command lines or enumeration.
static int materia_running(void) {
    DWORD id;
    WCHAR text[128];
    if (!ProcessIdToSessionId(GetCurrentProcessId(), &id)) return 0;
    if (swprintf(text, ARRAYSIZE(text), L"SELECT Name FROM Win32_Process WHERE Name='materia.exe' AND SessionId=%lu", id) < 0) return 0;
    BSTR space = SysAllocString(L"ROOT\\CIMV2"), lang = SysAllocString(L"WQL"), query = SysAllocString(text);
    IWbemLocator *locator = NULL;
    IWbemServices *services = NULL;
    IEnumWbemClassObject *matches = NULL;
    IWbemClassObject *match = NULL;
    ULONG count = 0;
    int found = 0;
    if (space && lang && query &&
        SUCCEEDED(CoCreateInstance(&CLSID_WbemLocator, NULL, CLSCTX_INPROC_SERVER, &IID_IWbemLocator, (void **)&locator)) &&
        SUCCEEDED(IWbemLocator_ConnectServer(locator, space, NULL, NULL, NULL, WBEM_FLAG_CONNECT_USE_MAX_WAIT, NULL, NULL, &services)) &&
        SUCCEEDED(CoSetProxyBlanket((IUnknown *)services, RPC_C_AUTHN_WINNT, RPC_C_AUTHZ_NONE, NULL,
                                    RPC_C_AUTHN_LEVEL_CALL, RPC_C_IMP_LEVEL_IMPERSONATE, NULL, EOAC_NONE)) &&
        SUCCEEDED(IWbemServices_ExecQuery(services, lang, query, WBEM_FLAG_FORWARD_ONLY | WBEM_FLAG_RETURN_IMMEDIATELY, NULL, &matches)) &&
        IEnumWbemClassObject_Next(matches, 500, 1, &match, &count) == S_OK && count == 1) found = 1;
    if (match) IWbemClassObject_Release(match);
    if (matches) IEnumWbemClassObject_Release(matches);
    if (services) IWbemServices_Release(services);
    if (locator) IWbemLocator_Release(locator);
    SysFreeString(query);
    SysFreeString(lang);
    SysFreeString(space);
    return found;
}

void yassp_status_sample(Sample *sample, size_t size, int startup) {
    if (size != sizeof(*sample)) return;
    FILETIME now;
    GetSystemTimeAsFileTime(&now);
    sample->sampled_utc = ticks(now);
    // E227 publishes an application title, not an executable basename.
    if (startup) sample->nekodorif = FindWindowW(NULL, L"\u732b\u3069\u308a\u3075") != NULL;
    if (FAILED(CoInitializeEx(NULL, COINIT_MULTITHREADED))) return;
    if (startup) sample->materia = materia_running();
    last_success(sample);
    history(sample);
    CoUninitialize();
}
