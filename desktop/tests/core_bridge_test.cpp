#include "CoreBridge.hpp"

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

bool writeMinimalWav(const fs::path& path) {
    const unsigned char wav[] = {
        'R','I','F','F', 44,0,0,0, 'W','A','V','E',
        'f','m','t',' ', 16,0,0,0, 1,0, 1,0,
        0x80,0xBB,0,0, 0,0x77,1,0, 2,0, 16,0,
        'd','a','t','a', 8,0,0,0, 0,0, 0x40,0x1F, 0x00,0x40, 0xC0,0xE0
    };
    std::ofstream out(path, std::ios::binary);
    if (!out) return false;
    out.write(reinterpret_cast<const char*>(wav), sizeof(wav));
    return out.good();
}

} // namespace

int main() {
    WS_CHECK(ws::Engine::abiVersion() == WS_ABI_VERSION);
    WS_CHECK((ws::Engine::capabilities() & WS_CAP_ENGINE_HANDLE) != 0);
    WS_CHECK(ws::Engine::coreDecodesPath("impact.wav"));
    WS_CHECK(!ws::Engine::coreDecodesPath("impact.mp3"));

    const fs::path tempRoot = fs::temp_directory_path() / "wavesearch-desktop-bridge-test";
    std::error_code ec;
    fs::remove_all(tempRoot, ec);
    fs::create_directories(tempRoot / "fx");

    const fs::path wavPath = tempRoot / "fx" / "metal_hit.wav";
    const fs::path dbPath = tempRoot / "catalog.sqlite";
    const fs::path backupPath = tempRoot / "backup.sqlite";
    WS_CHECK(writeMinimalWav(wavPath));

    {
        ws::Engine engine;
        std::string error;
        WS_CHECK(engine.open(dbPath.string(), &error));
        WS_CHECK(engine.isOpen());

        WS_CHECK(engine.indexFolder(1, tempRoot.string(), WS_INDEX_FAST, &error));
        WS_CHECK(engine.folderCount(1) == 1);

        ws::QueryHandle query;
        auto page = engine.search(query, "metal", 1, true);
        WS_CHECK(!page.cancelled && page.error.empty());
        WS_CHECK(page.files.size() == 1);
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

        WS_CHECK(engine.setFavourite(hit.fileId, true, &error));
        auto favs = engine.listFavourites(query);
        WS_CHECK(favs.files.size() == 1);
        auto json = engine.exportSelectsJson(&error);
        WS_CHECK(json.has_value() && json->find("metal_hit.wav") != std::string::npos);

        auto status = engine.refinementStatus();
        WS_CHECK(status.has_value());
        WS_CHECK(status->waveformReady + status->waveformPending >= 1);

        auto peaks = engine.waveformPreview(wavPath.string(), 32);
        WS_CHECK(peaks.size() == 32);

        auto integrity = engine.integrityCheck(true, &error);
        WS_CHECK(integrity.has_value() && integrity->errorsFound == 0);

        WS_CHECK(engine.backupCreate(backupPath.string(), &error));
        WS_CHECK(engine.removeFolder(1, &error));
        WS_CHECK(engine.folderCount(1) == 0);
        WS_CHECK(engine.backupRestore(backupPath.string(), &error));
        WS_CHECK(engine.folderCount(1) == 1);

        auto afterRestore = engine.search(query, "metal", 1, true);
        WS_CHECK(afterRestore.files.size() == 1);

        // Cancelled handle must short-circuit cleanly.
        query.cancel();
        auto cancelled = engine.search(query, "metal", 1, true);
        WS_CHECK(cancelled.cancelled);
    }

    fs::remove_all(tempRoot, ec);
    std::cout << "PASS: desktop CoreBridge C++20 lifecycle, search, metadata, selects, waveform and backup/restore\n";
    return 0;
}
