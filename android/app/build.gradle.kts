import java.util.Properties
import java.io.FileInputStream

plugins {
    id("com.android.application")
    // START: FlutterFire Configuration
    id("com.google.gms.google-services")
    id("com.google.firebase.crashlytics")
    // END: FlutterFire Configuration
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}

android {
    namespace = "com5vnetwork.vproxy"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = "29.0.14206865"

    buildFeatures {
        resValues = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
        // Flag to enable support for the new language APIs
        isCoreLibraryDesugaringEnabled = true
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
            applicationId = "com5vnetwork.vproxy"
            // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 26
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    // 签名配置可选：未配置 UPLOAD_KEY / KEY_PROPERTY 时使用 debug 签名，
    // 避免产出无法安装的未签名 APK，同时避免 keystoreProperties 为空导致
    // `null cannot be cast to non-null type kotlin.String`。
    val hasReleaseKeystore = keystoreProperties.containsKey("keyAlias") &&
            keystoreProperties.containsKey("keyPassword") &&
            keystoreProperties.containsKey("storeFile") &&
            keystoreProperties.containsKey("storePassword")

    signingConfigs {
        if (hasReleaseKeystore) {
            create("release") {
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
                storeFile = keystoreProperties["storeFile"]?.let { file(it) }
                storePassword = keystoreProperties["storePassword"] as String
            }
        }
    }

    buildTypes {
        release  {
            signingConfig = if (signingConfigs.findByName("release") != null) {
                signingConfigs.getByName("release")
            } else {
                // 无发布密钥时回退到 debug 签名，保证 APK 可安装
                signingConfigs.getByName("debug")
            }
        }
    }

    // 关闭 release 构建的 lint 检查。
    // 原因：依赖插件的 lintVitalAnalyzeRelease 在部分 AGP + JDK17 组合下会因
    // Android Lint 自身 bug 崩溃（NoSuchMethodError: List.removeLast，
    // CommentDetector），导致 appbundle 构建失败，与业务代码无关。
    lint {
        checkReleaseBuilds = false
        abortOnError = false
    }

    flavorDimensions += "default"
    productFlavors {
        create("staging") {
            dimension = "default"
            resValue(
                type = "string",
                name = "app_name",
                value = "V")
            applicationIdSuffix = ".staging"
        }
        create("production") {
            dimension = "default"
            resValue(
                type = "string",
                name = "app_name",
                value = "VX")
            applicationIdSuffix = ""
        }
        create("apk") {
            dimension = "default"
            resValue(
                type = "string",
                name = "app_name",
                value = "VX")
            applicationIdSuffix = ""
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_11
    }
}

flutter {
    source = "../.."
}

repositories {
    flatDir {
        dirs("../../../tm-plugin/tm_android/android/libs")
    }
}

dependencies {
    implementation(files("../../../tm-plugin/tm_android/android/libs/x.aar"))
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
    // implementation("com.google.android.play:integrity:1.4.0")
    // implementation(name: "x", ext: "aar")
}