plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

// Version code/name can be passed from CI: gradle bundleRelease -PversionCode=123 -PversionName=4.1.0
// Google Play rejects an upload whose versionCode is not higher than every earlier upload.
val appVersionCode = (project.findProperty("versionCode") as String?)?.toInt() ?: 41
val appVersionName = (project.findProperty("versionName") as String?) ?: "4.1.0"

// Upload key for Google Play. Never commit the keystore or passwords: CI writes the
// keystore from GitHub secrets and passes these as environment variables.
val uploadStoreFile = System.getenv("UPLOAD_KEYSTORE_FILE")
val hasUploadKey = !uploadStoreFile.isNullOrBlank() && file(uploadStoreFile).exists()

android {
    namespace = "com.stitchtech.kaprasilai"
    compileSdk = 36

    defaultConfig {
        // Do not change: this is the app's permanent identity on Google Play.
        applicationId = "com.stitchtech.kaprasilai.v4"
        minSdk = 24
        // Google Play requires new apps and updates to target API 36 (Android 16).
        targetSdk = 36
        versionCode = appVersionCode
        versionName = appVersionName
    }

    signingConfigs {
        getByName("debug") {
            val ksFile = file("debug.keystore")
            if (ksFile.exists()) {
                storeFile = ksFile
                storePassword = "android"
                keyAlias = "androiddebugkey"
                keyPassword = "android"
            }
        }
        if (hasUploadKey) {
            create("upload") {
                storeFile = file(uploadStoreFile!!)
                storePassword = System.getenv("UPLOAD_KEYSTORE_PASSWORD")
                keyAlias = System.getenv("UPLOAD_KEY_ALIAS")
                keyPassword = System.getenv("UPLOAD_KEY_PASSWORD")
            }
        }
    }

    buildTypes {
        getByName("debug") {
            signingConfig = signingConfigs.getByName("debug")
        }
        getByName("release") {
            isMinifyEnabled = false
            if (hasUploadKey) {
                signingConfig = signingConfigs.getByName("upload")
            }
        }
    }

    buildFeatures {
        buildConfig = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions {
        jvmTarget = "17"
    }
}

dependencies {
    implementation("androidx.core:core-ktx:1.16.0")
    implementation("androidx.appcompat:appcompat:1.7.1")
    implementation("androidx.activity:activity-ktx:1.10.1")
}
