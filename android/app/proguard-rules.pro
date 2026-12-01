# kotlinx.serialization and OkHttp ship their own consumer rules.
-keepclassmembers class com.lazysend.lazysend.** {
    *** Companion;
    kotlinx.serialization.KSerializer serializer(...);
}
-keepattributes *Annotation*, InnerClasses

# The generated bindings of the Rust cores are reached by JNA through names and reflection.
-keep class uniffi.** { *; }
-keep class com.sun.jna.** { *; }
-dontwarn java.awt.**
-dontwarn com.sun.jna.**
