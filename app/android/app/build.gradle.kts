import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// The release signing key: android/key.properties, git-ignored (key.properties.example).
val signingKey = Properties().apply {
    val file = rootProject.file("key.properties")
    if (file.exists()) file.inputStream().use(::load)
}

android {
    namespace = "app.holebridge.holebridge"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "app.holebridge.holebridge"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        // Android 10+: flutter_pear_bare's floor (architecture.md#platforms).
        minSdk = 29
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // Instrumented tests under app/src/androidTest (connectedDebugAndroidTest).
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"

        // The ABIs come from Flutter's Gradle plugin (arm64-v8a, armeabi-v7a, x86_64). Do not set
        // abiFilters here: it conflicts with flutter build apk --split-per-abi.
        externalNativeBuild {
            cmake {
                // Plain C with no STL, so do not link libc++ into the APK.
                arguments += listOf("-DANDROID_STL=none")
            }
        }
    }

    // libholebridge_tun.so: the VPN network stack and its JNI glue.
    externalNativeBuild {
        cmake {
            path = file("../../native/CMakeLists.txt")
            version = "3.22.1"
        }
    }

    signingConfigs {
        if (!signingKey.isEmpty) {
            create("release") {
                storeFile = rootProject.file(signingKey.getProperty("storeFile"))
                storePassword = signingKey.getProperty("storePassword")
                keyAlias = signingKey.getProperty("keyAlias")
                keyPassword = signingKey.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            // Without key.properties a release build has the debug key, so `flutter run --release` works. Stores
            // refuse it, and app-release.yml checks the signer before it uploads anything.
            signingConfig = signingConfigs.getByName(if (signingKey.isEmpty) "debug" else "release")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    // JVM unit tests under app/src/test (testDebugUnitTest). Pinned exactly.
    testImplementation("junit:junit:4.13.2")
    // The WebView shim (webview/AndroidWebViewOps.kt): profiles and WebViewCompat. The plugin's own copy is not on
    // the app's compile classpath. Same version as webview_flutter_android 4.14.1 uses (THIRD_PARTY_NOTICES.md).
    implementation("androidx.webkit:webkit:1.15.0")
    // Scan QR (scanner/): CameraX shows the camera and hands over the frames, ZXing reads the code (D43). Pinned
    // exactly (THIRD_PARTY_NOTICES.md).
    implementation("androidx.camera:camera-camera2:1.6.1")
    implementation("androidx.camera:camera-lifecycle:1.6.1")
    implementation("androidx.camera:camera-view:1.6.1")
    implementation("com.google.zxing:core:3.5.4")
    // Instrumented tests only; not in the release APK. Pinned exactly, at the versions Flutter's integration_test
    // already puts on the debug runtime classpath (runner 1.3.0): AGP keeps the test classpath consistent with it.
    // androidx.test:core (ActivityScenario) is left out: its 1.3.0 manifest fails the Android 12 exported check, and
    // a newer one conflicts with that classpath. The test uses runner's AndroidJUnit4 and rules' ActivityTestRule.
    androidTestImplementation("androidx.test:runner:1.3.0")
    androidTestImplementation("androidx.test:rules:1.2.0")
}
