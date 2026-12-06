import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("dev.flutter.flutter-gradle-plugin")
}

// Release signing: android/key.properties (git-ignored) points at the keystore.
// A release or profile build without it FAILS, because falling back to the
// debug key made APKs that look like releases but cannot update (or be updated
// by) the real app: Android refuses an update signed with another key. Two
// ways around it, both for builds that are never published:
//   -PallowDebugSigning=true   (flutter: --android-project-arg=allowDebugSigning=true)
//   an appIdSuffix build (the benchmark app), which installs beside the real
//   app and shares nothing with it.
// Debug builds are always debug-signed.
val keyProperties = Properties().apply {
    val file = rootProject.file("key.properties")
    if (file.exists()) FileInputStream(file).use { load(it) }
}
val hasReleaseKey = keyProperties.containsKey("storeFile")
val debugSigningAllowed =
    project.findProperty("allowDebugSigning") == "true" || project.hasProperty("appIdSuffix")

android {
    namespace = "dev.senzu.term"
    compileSdk = 36
    ndkVersion = "23.2.8568313"

    compileOptions {
        // flutter_local_notifications uses java.time and needs desugaring.
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    // Native code compressed in the APK. AGP's default stores .so files raw
    // (Android maps them straight from the APK), which suits a store that
    // compresses the download itself. This app is downloaded whole from a
    // GitHub release, on the radio, at every update: raw libraries were 45 of
    // its 49 MiB, and deflate takes them to about 20 (measured on 0.1.11:
    // libapp.so 11.9 -> 4.8 MiB, libflutter.so 11.2 -> 5.2 MiB for arm64).
    // The cost is on the phone: Android extracts the libraries at install,
    // so the space used after install stays about the same.
    androidResources {
        noCompress += "tgz"
    }

    packaging {
        jniLibs {
            useLegacyPackaging = true
            keepDebugSymbols += listOf(
                "**/libproot.so",
                "**/libproot_loader.so",
                "**/libthothdock.so",
                "**/libdocker.so",
                "**/libthothdockbwrap.so",
                "**/libthothdocksnap.so",
            )
        }
    }

    defaultConfig {
        // `--android-project-arg=appIdSuffix=.kbbench` installs a benchmark build
        // beside the real app (own data, own icon) instead of over it.
        applicationId = "dev.senzu.term" + (project.findProperty("appIdSuffix") as String? ?: "")
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 26
        targetSdk = 36
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = 5201
        versionName = "0.1.77"

        manifestPlaceholders["applicationName"] = "android.app.Application"

        ndk {
            abiFilters.clear()
            abiFilters.add("arm64-v8a")
        }
    }

    signingConfigs {
        if (keyProperties.containsKey("storeFile")) {
            create("release") {
                storeFile = file(keyProperties.getProperty("storeFile"))
                storePassword = keyProperties.getProperty("storePassword")
                keyAlias = keyProperties.getProperty("keyAlias")
                keyPassword = keyProperties.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.findByName("release")
                ?: signingConfigs.getByName("debug")
        }
        // Profile build type (adicionado pelo Flutter se presente, ou definido aqui se ausente)
        maybeCreate("profile").apply {
            signingConfig = signingConfigs.findByName("release")
                ?: signingConfigs.getByName("debug")
        }
    }

    val thothTermDir = rootProject.file("../../native")

    sourceSets {
        getByName("main") {
            jniLibs.directories.add("build/garden/jniLibs")
            assets.directories.addAll(listOf(
                "build/garden/assets",
                File(thothTermDir, "garden-debian/src/main/assets").absolutePath,
                File(thothTermDir, "garden-debian/build/garden/rootfs-assets").absolutePath,
                File(thothTermDir, "garden-arch/src/main/assets").absolutePath,
            ))
        }
    }
}

// Phones only: a plugin (jni) ships x86 libraries that the ARM-only release
// would otherwise carry for no device. Excluded per release variant, because
// the Flutter plugin replaces a build type's `ndk.abiFilters`, and an x86
// emulator's debug build still needs them.
androidComponents {
    onVariants(selector().withBuildType("release")) { variant ->
        variant.packaging.jniLibs.excludes.addAll(listOf("lib/x86/**", "lib/x86_64/**"))
    }
}

gradle.taskGraph.whenReady {
    val signsRelease = allTasks.any { it.project == project && (it.name.endsWith("Release") || it.name.endsWith("Profile")) }
    if (signsRelease && !hasReleaseKey && !debugSigningAllowed) {
        throw GradleException(
            "No release signing key: create android/key.properties (storeFile, storePassword, keyAlias, " +
                "keyPassword; see README, 'Android release build'). A build signed with the debug key " +
                "cannot update the released app. For a build you will not publish, pass " +
                "--android-project-arg=allowDebugSigning=true.",
        )
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
    implementation("androidx.core:core-ktx:1.13.1")
    implementation("androidx.appcompat:appcompat:1.6.1")
    implementation(project(":emulatorview"))
    implementation(project(":libtermexec"))
    implementation(project(":garden-common"))
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20250517")
}

flutter {
    source = "../.."
}

val gardenDir = layout.buildDirectory.dir("garden").get().asFile
val thothTermRoot = rootProject.file("../../native")

val buildProotRuntime = tasks.register<Exec>("buildProotRuntime") {
    description = "Build the PRoot runtime from pinned source for dev.senzu.term."
    group = "build"
    val jniOut = File(gardenDir, "jniLibs")
    val assetsOut = File(gardenDir, "assets/runtime")
    workingDir = projectDir
    commandLine("sh", File(thothTermRoot, "garden-common/tools/build-proot.sh").absolutePath)
    environment("THOTHTERM_APPLICATION_ID", "dev.senzu.term")
    inputs.property("applicationId", "dev.senzu.term")
    environment("THOTHTERM_NDK_VERSION", android.ndkVersion)
    environment("THOTHTERM_JNI_DIR", jniOut)
    environment("THOTHTERM_RUNTIME_ASSETS", assetsOut)
    environment("THOTHTERM_PROOT_BUILD_DIR", File(gardenDir, "proot-src"))
    val ndkDir = androidComponents.sdkComponents.ndkDirectory
    doFirst {
        environment("ANDROID_NDK_HOME", ndkDir.get().asFile.absolutePath)
    }
    inputs.dir(File(thothTermRoot, "third_party/proot"))
    inputs.dir(File(thothTermRoot, "third_party/talloc"))
    inputs.dir(File(thothTermRoot, "third_party/libandroid-shmem"))
    inputs.dir(File(thothTermRoot, "garden-common/patches"))
    inputs.file(File(thothTermRoot, "garden-common/tools/build-proot.sh"))
    inputs.file(File(thothTermRoot, "garden-common/tools/check-runtime-ids.sh"))
    outputs.file(File(jniOut, "arm64-v8a/libproot.so"))
    outputs.file(File(jniOut, "arm64-v8a/libproot_loader.so"))
    outputs.file(File(assetsOut, "arm64-v8a/libtalloc.so.2"))
    outputs.file(File(assetsOut, "arm64-v8a/libandroid-shmem.so"))
}

val stageDebianRootfs = tasks.register("stageDebianRootfs") {
    description = "Verify and stage the pinned Debian rootfs archive."
    group = "build"
    val distroFile = File(thothTermRoot, "garden-debian/src/main/assets/garden/distro.properties")
    val distroProps = Properties().apply {
        distroFile.inputStream().use { load(it) }
    }
    val assetName = distroProps.getProperty("assetName")
    val expectedSize = distroProps.getProperty("compressedSize").toLong()
    val target = File(thothTermRoot, "garden-debian/build/garden/rootfs-assets/garden/rootfs/$assetName")

    inputs.file(distroFile)
    outputs.file(target)

    doLast {
        if (!target.exists() || target.length() != expectedSize) {
            throw GradleException("Debian rootfs not found or invalid size at ${target.absolutePath}")
        }
    }
}

val stageThothDock = tasks.register<Exec>("stageThothDock") {
    description = "Build ThothDock daemon, CLI, bwrap, snap, and Engine Guard packages from pinned source."
    group = "build"
    val jniOut = File(gardenDir, "jniLibs")
    val assetsOut = File(gardenDir, "assets")
    val pins = File(thothTermRoot, "garden-common/thothdock/thothdock.properties")
    val stageScript = File(thothTermRoot, "garden-common/tools/stage-thothdock.sh")
    val thothDockSrc = File(thothTermRoot, "third_party/thothdock")
    val dockerCliSrc = File(thothTermRoot, "third_party/docker-cli")
    val toolsDir = rootProject.file("tools")

    workingDir = projectDir
    commandLine(
        "sh",
        stageScript.absolutePath,
        pins.absolutePath,
        thothDockSrc.absolutePath,
        dockerCliSrc.absolutePath,
        jniOut.absolutePath,
        assetsOut.absolutePath,
        File(gardenDir, "thothdock-work").absolutePath,
    )
    doFirst {
        val currentPath = System.getenv("PATH") ?: ""
        val pathWithFallback = if (currentPath.isEmpty()) toolsDir.absolutePath else "$currentPath${File.pathSeparator}${toolsDir.absolutePath}"
        environment("PATH", pathWithFallback)
    }

    inputs.file(pins)
    inputs.file(stageScript)
    inputs.file(File(toolsDir, "dpkg-deb"))
    inputs.file(File(thothDockSrc, "engine-guard/build.sh"))
    outputs.file(File(jniOut, "arm64-v8a/libthothdock.so"))
    outputs.file(File(jniOut, "arm64-v8a/libdocker.so"))
    outputs.file(File(jniOut, "arm64-v8a/libthothdockbwrap.so"))
    outputs.file(File(jniOut, "arm64-v8a/libthothdocksnap.so"))
    outputs.file(File(assetsOut, "thothdock/components.properties"))
    outputs.file(File(assetsOut, "thothdock/engine-guard/SHA256SUMS"))
}

tasks.named("preBuild").configure {
    dependsOn(buildProotRuntime, stageDebianRootfs, stageThothDock)
}

