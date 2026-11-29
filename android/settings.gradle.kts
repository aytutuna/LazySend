pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
    }
}

rootProject.name = "LazySend"
include(":app")

// The Rust link core: its bindings and libraries come from scripts/rust_link_android.sh, into .scratch/rust-link-android.
include(":rustlink")
