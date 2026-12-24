#include "CoreBridge.hpp"

#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>
#include <vector>

namespace fs = std::filesystem;

namespace {

void check(bool condition, const char* expr, int line) {
    if (!condition) {
        std::cerr << "FAIL at line " << line << ": " << expr << "\n";
        std::exit(1);
    }
}

#define WS_CHECK(expr) check(static_cast<bool>(expr), #expr, __LINE__)

bool writeToneWav(const fs::path& path, uint32_t sampleRate, uint32_t seconds) {
    const uint32_t frames = sampleRate * seconds;
    const uint32_t dataSize = frames * 2;
    std::vector<uint8_t> bytes(44 + dataSize, 0);
    auto writeU32 = [&](size_t off, uint32_t v) {
        bytes[off] = static_cast<uint8_t>(v & 0xFF);
        bytes[off + 1] = static_cast<uint8_t>((v >> 8) & 0xFF);
        bytes[off + 2] = static_cast<uint8_t>((v >> 16) & 0xFF);
        bytes[off + 3] = static_cast<uint8_t>((v >> 24) & 0xFF);
    };
    auto writeU16 = [&](size_t off, uint16_t v) {
        bytes[off] = static_cast<uint8_t>(v & 0xFF);
        bytes[off + 1] = static_cast<uint8_t>((v >> 8) & 0xFF);
    };
    const char riff[4] = {'R','I','F','F'};
    const char wave[4] = {'W','A','V','E'};
    const char fmt[4] = {'f','m','t',' '};
    const char data[4] = {'d','a','t','a'};
    std::copy(riff, riff + 4, bytes.begin());
    writeU32(4, 36 + dataSize);
    std::copy(wave, wave + 4, bytes.begin() + 8);
    std::copy(fmt, fmt + 4, bytes.begin() + 12);
    writeU32(16, 16);
    writeU16(20, 1);
    writeU16(22, 1);
    writeU32(24, sampleRate);
    writeU32(28, sampleRate * 2);
    writeU16(32, 2);
    writeU16(34, 16);
    std::copy(data, data + 4, bytes.begin() + 36);
    writeU32(40, dataSize);
    for (uint32_t i = 0; i < frames; ++i) {
        const double t = static_cast<double>(i) / static_cast<double>(sampleRate);
        const double v = 0.5 * std::sin(2.0 * 3.141592653589793 * (220.0 * t + 180.0 * t * t));
        const int16_t s = static_cast<int16_t>(v * 24000.0);
        bytes[44 + i * 2] = static_cast<uint8_t>(s & 0xFF);
        bytes[44 + i * 2 + 1] = static_cast<uint8_t>((s >> 8) & 0xFF);
    }
    std::ofstream out(path, std::ios::binary);
    if (!out) return false;
    out.write(reinterpret_cast<const char*>(bytes.data()), static_cast<std::streamsize>(bytes.size()));
    return out.good();
}

} // namespace

int main() {
    WS_CHECK(ws::Engine::abiVersion() == WS_ABI_VERSION);
    WS_CHECK((ws::Engine::capabilities() & WS_CAP_ENGINE_HANDLE) != 0);
    WS_CHECK((ws::Engine::capabilities() & WS_CAP_SPECTRUM) != 0);
    WS_CHECK(ws::Engine::coreDecodesPath("impact.wav"));
    WS_CHECK(!ws::Engine::coreDecodesPath("impact.mp3"));

    // Verify core Hann-windowed spectrum column computation.
    std::vector<float> sine(1024, 0.0f);
    for (size_t i = 0; i < sine.size(); ++i) {
        sine[i] = static_cast<float>(std::sin(2.0 * 3.141592653589793 * 32.0 * static_cast<double>(i) / 1024.0));
    }
    auto bins = ws::Engine::spectrumColumn({sine.data()}, 1024);
    WS_CHECK(bins.size() == 513);
    WS_CHECK(bins[32] > -20.0f && bins[32] > bins[0] + 20.0f);

    const fs::path tempRoot = fs::temp_directory_path() / "wavesearch-desktop-bridge-test";
    std::error_code ec;
    fs::remove_all(tempRoot, ec);
    fs::create_directories(tempRoot / "fx");

    const fs::path wavPath = tempRoot / "fx" / "metal_hit.wav";
    const fs::path mp3Path = tempRoot / "fx" / "compressed_hit.mp3";
    const fs::path dbPath = tempRoot / "catalog.sqlite";
    const fs::path backupPath = tempRoot / "backup.sqlite";
    WS_CHECK(writeToneWav(wavPath, 48000, 2));
    {
        std::ofstream fakeMp3(mp3Path, std::ios::binary);
        fakeMp3 << "ID3\x03\x00\x00\x00\x00\x00\x00dummy-compressed-fixture";
        WS_CHECK(fakeMp3.good());
    }

    {
        ws::Engine engine;
        std::string error;
        WS_CHECK(engine.open(dbPath.string(), &error));
        WS_CHECK(engine.isOpen());

        WS_CHECK(engine.indexFolder(1, tempRoot.string(), WS_INDEX_FAST, &error));
        WS_CHECK(engine.folderCount(1) == 2);

        ws::QueryHandle query;
        ws::PageRequest metal;
        metal.text = "metal";
        metal.folderId = 1;
        metal.lexicalOnly = true;
        auto page = engine.page(query, metal);
        WS_CHECK(!page.cancelled && page.error.empty());
        WS_CHECK(page.files.size() == 1 && page.total == 1 && !page.approximate);
        const auto& hit = page.files[0];
        WS_CHECK(hit.name == "metal_hit.wav");
        WS_CHECK(hit.fileId > 0);

        auto full = engine.fullPath(hit.fileId);
        WS_CHECK(full.has_value());
        WS_CHECK(fs::path(*full) == wavPath);

        auto meta = engine.fileMetadata(hit.fileId);
        WS_CHECK(meta.has_value());
        WS_CHECK(meta->channels == 1u);
        WS_CHECK(meta->sampleRate == 48000u);
        WS_CHECK(meta->bitDepth == 16u);

        // Portable selects: favourites, tags, collections, rename, JSON export.
        WS_CHECK(engine.setFavourite({hit.fileId}, true, &error));
        WS_CHECK(engine.editTag({hit.fileId}, "impact", true, &error));
        WS_CHECK(engine.renameSelects(WS_SELECTS_TAG, "impact", "metal-impact", &error));
        WS_CHECK(engine.editCollection({hit.fileId}, "trailer", 100, 900, true, &error));

        auto favs = engine.page(query, {.scope = WS_PAGE_FAVOURITES});
        WS_CHECK(favs.files.size() == 1);
        auto tagged = engine.page(query, {.scope = WS_PAGE_TAG, .text = "metal-impact"});
        WS_CHECK(tagged.files.size() == 1);
        auto col = engine.page(query, {.scope = WS_PAGE_COLLECTION, .text = "trailer"});
        WS_CHECK(col.files.size() == 1);

        auto json = engine.exportSelectsJson(&error);
        WS_CHECK(json.has_value() && json->find("metal-impact") != std::string::npos);

        // Host-decoded compressed audio refinement bridge (`ws_host_audio_*`).
        WS_CHECK(engine.hostAudioSetEnabled(true, &error));
        auto nextHost = engine.hostAudioNext(1, 0, &error);
        WS_CHECK(nextHost.has_value());
        WS_CHECK(fs::path(nextHost->path) == mp3Path);
        const uint32_t hostRate = 16000;
        const int64_t hostFrames = hostRate * 2;
        std::vector<float> hostPcm(static_cast<size_t>(hostFrames), 0.0f);
        for (int64_t i = 0; i < hostFrames; ++i) {
            const double t = static_cast<double>(i) / static_cast<double>(hostRate);
            hostPcm[static_cast<size_t>(i)] =
                static_cast<float>(0.45 * std::sin(2.0 * 3.141592653589793 * (220.0 * t + 180.0 * t * t)));
        }
        WS_CHECK(engine.hostAudioPublishPcm(*nextHost, hostPcm.data(), hostFrames, 1, hostRate,
                                            ws::Engine::refinementGeneration(), &error));
        WS_CHECK(engine.flushAcousticGroups(&error));
        // Search by catalog ID now reuses the stored compressed fingerprint without reopening disk audio.
        auto similar = engine.searchByExampleId(query, nextHost->fileId, 1, 8);
        WS_CHECK(!similar.cancelled && !similar.notAnalyzed && similar.error.empty());
        WS_CHECK(similar.files.size() >= 1);

        auto status = engine.refinementStatus();
        WS_CHECK(status.has_value());
        WS_CHECK(status->acousticReady >= 1);

        auto integrity = engine.integrityCheck(true, &error);
        WS_CHECK(integrity.has_value() && integrity->errorsFound == 0);

        WS_CHECK(engine.backupCreate(backupPath.string(), &error));
        WS_CHECK(engine.removeFolder(1, &error));
        WS_CHECK(engine.folderCount(1) == 0);
        WS_CHECK(engine.backupRestore(backupPath.string(), &error));
        WS_CHECK(engine.folderCount(1) == 2);

        auto afterRestore = engine.page(query, metal);
        WS_CHECK(afterRestore.files.size() == 1);

        // Cancelled handle must short-circuit cleanly.
        query.cancel();
        auto cancelled = engine.page(query, metal);
        WS_CHECK(cancelled.cancelled);
    }

    fs::remove_all(tempRoot, ec);
    std::cout << "PASS: desktop CoreBridge C++20 lifecycle, search, selects, host-audio, example search, spectrum and backup/restore\n";
    return 0;
}
