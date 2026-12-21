#pragma once

#include <cstdlib>
#include <filesystem>
#include <stdexcept>
#include <unistd.h>

// The engine writes preferences, presets and temporary SQLite databases.
// Keep the entire test process independent of the user's real session.
struct TestWorkspace {
    std::filesystem::path dir;

    TestWorkspace() {
        auto pattern = (std::filesystem::temp_directory_path() / "audacity-studio-XXXXXX").string();
        if (!mkdtemp(pattern.data())) throw std::runtime_error("Cannot create test workspace");
        dir = pattern;
        if (setenv("HOME", dir.c_str(), 1) || setenv("CFFIXED_USER_HOME", dir.c_str(), 1))
            throw std::runtime_error("Cannot isolate test preferences");
    }

    ~TestWorkspace() {
        std::error_code ignored;
        std::filesystem::remove_all(dir, ignored);
    }
};
