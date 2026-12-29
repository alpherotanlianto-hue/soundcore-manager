import java.util.Base64

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Flutter passes every --dart-define in Base64, separated by commas.
val offlineSpeech =
    (project.findProperty("dart-defines") as String?)
        .orEmpty()
        .split(",")
        .any { String(Base64.getDecoder().decode(it)) == "OFFLINE_SPEECH=true" }

android {
    namespace = "com.anker.anker_recorder"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.anker.anker_recorder"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        manifestPlaceholders["appLabel"] = "soundcore work AI"
        if (offlineSpeech) {
            // Its own ID, so that both versions can be installed together.
            applicationIdSuffix = ".offline"
            manifestPlaceholders["appLabel"] = "soundcore Offline"
        }
    }

    packaging {
        jniLibs {
            if (offlineSpeech) {
                // Released for 64-bit ARM phones only.
                excludes += listOf("lib/armeabi-v7a/**", "lib/x86/**", "lib/x86_64/**")
            } else {
                excludes += listOf("lib/*/libsherpa-onnx*.so", "lib/*/libonnxruntime.so")
            }
        }
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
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
