# LiteRT-LM: native code and reflection look these classes up by name.
-keep class com.google.ai.edge.litertlm.** { *; }
-keep class com.google.ai.edge.litert.** { *; }
-keep class com.google.gson.** { *; }
-keep class kotlin.reflect.** { *; }
-keep class kotlin.Metadata { *; }
-dontwarn com.google.ai.edge.**

# WorkManager (pulled in by LiteRT) builds its Room database reflectively at
# app start; R8 stripped WorkDatabase_Impl and the app died before launch.
-keep class * extends androidx.room.RoomDatabase { <init>(); }
-keep class androidx.work.impl.** { *; }
-keep class androidx.room.** { *; }
