# Project-specific R8 / ProGuard rules for Musico Android

# Preserve annotations, generics, and inner-class metadata required by kotlinx.serialization and JNI
-keepattributes *Annotation*, InnerClasses, Signature, EnclosingMethod

# kotlinx.serialization runtime & generated serializers
-keep,includedescriptorclasses class com.musico.model.** { *; }
-keep,includedescriptorclasses class com.musico.store.** { *; }
-keep,includedescriptorclasses class com.musico.cloud.** { *; }
-keep,includedescriptorclasses class com.musico.extensions.** { *; }
-keep,includedescriptorclasses class com.musico.lyrics.** { *; }
-keep,includedescriptorclasses class com.musico.ui.theme.** { *; }

-keepclassmembers class * {
    @kotlinx.serialization.Serializable *;
}
-keepclassmembers class **$Companion {
    kotlinx.serialization.KSerializer serializer(...);
}
-keepclasseswithmembers class * {
    public static kotlinx.serialization.KSerializer serializer(...);
}
-keep class **$serializer { *; }

# quickjs-kt JNI entrypoints & native bindings (quickjs-release.aar)
-keep class com.dokar.quickjs.** { *; }
-keepclassmembers class com.dokar.quickjs.** { *; }
-keep class kotlin.UByteArray { *; }
-keep class kotlin.UByteArray$* { *; }

# Keep Media3 playback service & notification classes referenced by manifest / reflection
-keep class com.musico.audio.MusicoPlaybackService { *; }
