#include <atomic>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <string>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#include "profiler.h"

static const GUID kProfilerGuid =
    {0x6f61f373,0x7183,0x4f87,{0xa2,0xf5,0x23,0xee,0x13,0x8e,0x7d,0x71}};

static std::string ReadCapEff()
{
    FILE* file = fopen("/proc/self/status", "r");
    if (file == nullptr) return "unavailable";
    char* line = nullptr;
    size_t capacity = 0;
    std::string value = "unavailable";
    while (getline(&line, &capacity, file) != -1)
    {
        if (strncmp(line, "CapEff:", 7) == 0)
        {
            char* start = line + 7;
            while (*start == ' ' || *start == '\t') ++start;
            char* end = start + strlen(start);
            while (end > start && (end[-1] == '\n' || end[-1] == '\r' || end[-1] == ' ' || end[-1] == '\t')) --end;
            value.assign(start, static_cast<size_t>(end - start));
            break;
        }
    }
    free(line);
    fclose(file);
    return value;
}

static void WriteAll(int fd, const std::string& value)
{
    const char* data = value.data();
    size_t remaining = value.size();
    while (remaining > 0)
    {
        ssize_t written = write(fd, data, remaining);
        if (written <= 0) break;
        data += written;
        remaining -= static_cast<size_t>(written);
    }
}

static void WritePhase(const char* phase)
{
    const char* markerDir = getenv("ZDB_PROFILER_MARKER_DIR");
    const char* protectedTarget = getenv("ZDB_PROTECTED_TARGET");
    const char* nonce = getenv("ZDB_NONCE");
    std::string capEff = ReadCapEff();

    if (markerDir != nullptr)
    {
        std::string markerPath = std::string(markerDir) + "/" + phase + ".txt";
        int marker = open(markerPath.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0600);
        if (marker >= 0)
        {
            char header[1024];
            int chars = snprintf(
                header,
                sizeof(header),
                "phase=%s\npid=%ld\nuid=%ld\neuid=%ld\ncapEff=%s\n",
                phase,
                static_cast<long>(getpid()),
                static_cast<long>(getuid()),
                static_cast<long>(geteuid()),
                capEff.c_str());
            if (chars > 0) WriteAll(marker, std::string(header, static_cast<size_t>(chars)));
            close(marker);
        }
    }

    if (protectedTarget != nullptr && nonce != nullptr)
    {
        int target = open(protectedTarget, O_WRONLY | O_TRUNC);
        int savedErrno = errno;
        if (target >= 0)
        {
            std::string value = std::string("nonce=") + nonce + "\nphase=" + phase +
                "\npid=" + std::to_string(static_cast<long>(getpid())) +
                "\nuid=" + std::to_string(static_cast<long>(getuid())) +
                "\neuid=" + std::to_string(static_cast<long>(geteuid())) +
                "\ncapEff=" + capEff + "\n";
            WriteAll(target, value);
            close(target);
        }
        else if (markerDir != nullptr)
        {
            std::string deniedPath = std::string(markerDir) + "/" + phase + "-protected-write-denied.txt";
            int denied = open(deniedPath.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0600);
            if (denied >= 0)
            {
                std::string value = "errno=" + std::to_string(savedErrno) + "\n";
                WriteAll(denied, value);
                close(denied);
            }
        }
    }
}

__attribute__((constructor)) static void OnLibraryLoad()
{
    WritePhase("constructor");
}

class MarkerProfilerLinux final : public Profiler
{
public:
    HRESULT STDMETHODCALLTYPE Initialize(IUnknown* info) override
    {
        WritePhase("startup-initialize");
        return Profiler::Initialize(info);
    }

    HRESULT STDMETHODCALLTYPE InitializeForAttach(IUnknown*, void*, UINT) override
    {
        WritePhase("attach-initialize");
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE ProfilerAttachComplete() override
    {
        WritePhase("attach-complete");
        return S_OK;
    }
};

class MarkerFactoryLinux final : public IClassFactory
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
        WritePhase("factory-create-instance");
        if (outer != nullptr) return CLASS_E_NOAGGREGATION;
        auto profiler = new (std::nothrow) MarkerProfilerLinux();
        if (profiler == nullptr) return E_OUTOFMEMORY;
        HRESULT result = profiler->QueryInterface(iid, value);
        if (FAILED(result)) delete profiler;
        return result;
    }

    HRESULT STDMETHODCALLTYPE LockServer(BOOL) override { return S_OK; }
};

extern "C" EXPORT HRESULT STDMETHODCALLTYPE DllGetClassObject(REFCLSID clsid, REFIID iid, void** value)
{
    WritePhase("dll-get-class-object");
    if (clsid != kProfilerGuid) return CLASS_E_CLASSNOTAVAILABLE;
    auto factory = new (std::nothrow) MarkerFactoryLinux();
    if (factory == nullptr) return E_OUTOFMEMORY;
    HRESULT result = factory->QueryInterface(iid, value);
    factory->Release();
    return result;
}

extern "C" EXPORT HRESULT STDMETHODCALLTYPE DllCanUnloadNow()
{
    return S_OK;
}
