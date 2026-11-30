plugins {
    alias(libs.plugins.android.library)
}

// The generated Kotlin (kotlin/) and the cargo-ndk output (jniLibs/) of scripts/rust_link_android.sh; -Plazysend.rustLink names another folder.
val rustLink = file(providers.gradleProperty("lazysend.rustLink").orElse(rootDir.resolve("../.scratch/rust-link-android").path).get())
// A build that is not asked for anything (an IDE sync, `gradlew tasks`) still configures; the tasks that need the core fail without it.
val checkRustLink = tasks.register("checkRustLink") {
    val generated = rustLink.resolve("kotlin")
    doFirst {
        if (!generated.isDirectory) {
            throw GradleException("The Rust link core is not built: run scripts/rust_link_android.sh build <LazyKit checkout>")
        }
    }
}
tasks.configureEach { if (name == "preBuild") dependsOn(checkRustLink) }

android {
    namespace = "com.lazysend.rustlink"
    compileSdk = 37

    defaultConfig {
        minSdk = 26
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

androidComponents {
    onVariants { variant ->
        variant.sources.kotlin?.addStaticSourceDirectory(rustLink.resolve("kotlin").path)
        variant.sources.jniLibs?.addStaticSourceDirectory(rustLink.resolve("jniLibs").path)
        variant.sources.assets?.addStaticSourceDirectory(rustLink.resolve("assets").path)
        variant.androidTest?.sources?.assets?.addStaticSourceDirectory(rootProject.file("../testdata/link").path)
    }
}

dependencies {
    api("${libs.jna.get().module}:${libs.versions.jna.get()}@aar")
    implementation(libs.coroutines.android)

    androidTestImplementation(libs.androidx.test.runner)
    androidTestImplementation(libs.androidx.test.ext.junit)
    androidTestImplementation(libs.serialization.json)
}
