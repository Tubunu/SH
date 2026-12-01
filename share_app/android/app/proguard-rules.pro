# Flutter & FRB / JNI keep rules for Share Android release build
-keep class com.hengye.share.** { *; }
-keep class io.flutter.** { *; }
-keep class com.sun.jna.** { *; }
-keepclassmembers class * {
    native <methods>;
}
-dontwarn java.awt.**
-dontwarn javax.lang.model.**
-dontwarn org.slf4j.**
-dontwarn com.google.android.play.core.**
