#define NOMINMAX
#include <windows.h>
#include <atomic>
#include <cassert>
#include <new>
#include "profiler.h"

static const GUID kProfilerGuid =
    {0x6f61f373,0x7183,0x4f87,{0xa2,0xf5,0x23,0xee,0x13,0x8e,0x7d,0x71}};

static DWORD IntegrityRid()
{
    HANDLE token = nullptr;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return 0;
    DWORD needed = 0;
    GetTokenInformation(token, TokenIntegrityLevel, nullptr, 0, &needed);
    BYTE* bytes = new (std::nothrow) BYTE[needed];
    if (bytes == nullptr) { CloseHandle(token); return 0; }
    DWORD rid = 0;
    if (GetTokenInformation(token, TokenIntegrityLevel, bytes, needed, &needed))
    {
        auto label = reinterpret_cast<TOKEN_MANDATORY_LABEL*>(bytes);
        DWORD count = *GetSidSubAuthorityCount(label->Label.Sid);
        rid = *GetSidSubAuthority(label->Label.Sid, count - 1);
    }
    delete[] bytes;
    CloseHandle(token);
    return rid;
}

static void WritePhase(const wchar_t* phase)
{
    wchar_t dir[32768];
    DWORD length = GetEnvironmentVariableW(L"ZDB_PROFILER_MARKER_DIR", dir, ARRAYSIZE(dir));
    if (length == 0 || length >= ARRAYSIZE(dir)) return;

    wchar_t path[32768];
    if (swprintf_s(path, ARRAYSIZE(path), L"%s\\%s.txt", dir, phase) < 0) return;

    HANDLE file = CreateFileW(path, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr,
                              CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return;

    wchar_t text[1024];
    int chars = swprintf_s(text, ARRAYSIZE(text),
        L"phase=%s\r\npid=%lu\r\nintegrityRid=%lu\r\n",
        phase, GetCurrentProcessId(), IntegrityRid());
    if (chars > 0)
    {
        DWORD written = 0;
        WriteFile(file, text, static_cast<DWORD>(chars * sizeof(wchar_t)), &written, nullptr);
    }
    CloseHandle(file);
}

BOOL APIENTRY DllMain(HMODULE, DWORD reason, LPVOID)
{
    if (reason == DLL_PROCESS_ATTACH)
    {
        WritePhase(L"dllmain");
    }
    return TRUE;
}

class MarkerProfiler final : public Profiler
{
public:
    HRESULT STDMETHODCALLTYPE Initialize(IUnknown* info) override
    {
        WritePhase(L"startup-initialize");
        return Profiler::Initialize(info);
    }

    HRESULT STDMETHODCALLTYPE InitializeForAttach(IUnknown*, void*, UINT) override
    {
        WritePhase(L"attach-initialize");
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE ProfilerAttachComplete() override
    {
        WritePhase(L"attach-complete");
        return S_OK;
    }
};

class MarkerFactory final : public IClassFactory
{
    std::atomic<ULONG> refs{1};
public:
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID iid, void** value) override
    {
        if (value == nullptr) return E_POINTER;
        if (iid == IID_IUnknown || iid == IID_IClassFactory)
        {
            *value = this;
            AddRef();
            return S_OK;
        }
        *value = nullptr;
        return E_NOINTERFACE;
    }

    ULONG STDMETHODCALLTYPE AddRef() override { return ++refs; }

    ULONG STDMETHODCALLTYPE Release() override
    {
        ULONG value = --refs;
        if (value == 0) delete this;
        return value;
    }

    HRESULT STDMETHODCALLTYPE CreateInstance(IUnknown* outer, REFIID iid, void** value) override
    {
        WritePhase(L"factory-create-instance");
        if (outer != nullptr) return CLASS_E_NOAGGREGATION;
        auto profiler = new (std::nothrow) MarkerProfiler();
        if (profiler == nullptr) return E_OUTOFMEMORY;
        HRESULT result = profiler->QueryInterface(iid, value);
        if (FAILED(result)) delete profiler;
        return result;
    }

    HRESULT STDMETHODCALLTYPE LockServer(BOOL) override { return S_OK; }
};

STDAPI DllGetClassObject(REFCLSID clsid, REFIID iid, void** value)
{
    WritePhase(L"dll-get-class-object");
    if (clsid != kProfilerGuid) return CLASS_E_CLASSNOTAVAILABLE;
    auto factory = new (std::nothrow) MarkerFactory();
    if (factory == nullptr) return E_OUTOFMEMORY;
    HRESULT result = factory->QueryInterface(iid, value);
    factory->Release();
    return result;
}

STDAPI DllCanUnloadNow()
{
    return S_OK;
}
