plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

// 私服版签名：CI / 本地正式构建通过环境变量注入专用 keystore（见 signing/SIGNING.local.md）。
// 缺变量时回退 debug 签名，保证静态检查不被签名材料卡死；正式分发必须注入。
val keystoreFile = System.getenv("POKE_KEYSTORE_FILE")
val keystorePassword = System.getenv("POKE_KEYSTORE_PASSWORD")
val envKeyAlias = System.getenv("POKE_KEY_ALIAS")
val envKeyPassword = System.getenv("POKE_KEY_PASSWORD")
val hasReleaseSigning = listOf(keystoreFile, keystorePassword, envKeyAlias, envKeyPassword)
    .all { !it.isNullOrBlank() }

android {
    namespace = "com.joexuyi.pokeexpedition"
    compileSdk = 34

    defaultConfig {
        applicationId = "com.joexuyi.pokeexpedition"
        minSdk = 24
        targetSdk = 34
        // 与官方 3.1.0 对齐的身份（appIdentity().apk / version 均取自这里）：
        // 官方 3.1.0 的 versionCode = 63、versionName = "3.1.0"。
        versionCode = 63
        versionName = "3.1.0"
    }

    signingConfigs {
        if (hasReleaseSigning) {
            create("pokeRelease") {
                storeFile = file(keystoreFile!!)
                storePassword = keystorePassword
                keyAlias = envKeyAlias
                keyPassword = envKeyPassword
                storeType = "PKCS12"
            }
        }
    }

    buildTypes {
        debug {
            isMinifyEnabled = false
        }
        release {
            isMinifyEnabled = false
            isShrinkResources = false
            signingConfig = if (hasReleaseSigning) {
                signingConfigs.getByName("pokeRelease")
            } else {
                signingConfigs.getByName("debug")
            }
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions {
        jvmTarget = "17"
    }

    // www 资源 1.8 万个文件，避免逐个压缩拖慢构建；与官方包一致走存储式打包的图片类不再二次压缩
    androidResources {
        noCompress += listOf("png", "jpg", "jpeg", "webp", "mp3", "wav", "ogg", "m4a", "woff2", "woff", "ttf")
    }
}

dependencies {
    implementation("androidx.webkit:webkit:1.11.0")
    implementation("androidx.core:core-ktx:1.13.1")
}
