# device_calendar turns these classes into JSON by field name. When R8 renames
# the fields, the app finds no calendars and cannot save events. Only release
# builds are affected.
-keep class com.builttoroam.devicecalendar.** { *; }
