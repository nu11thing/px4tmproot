Note: this repo does NOT contain any kind of code, this was supposed to be a archive of files and methods to achieve temporary root for Google Pixel 4(flame) for personal use.<br>
Another note: THE live_setup_safe.sh IS UNTESTED AND VIBECODED. I WILL NOT BE RESPONSIBLE IF YOU STILL TRY TO RUN IT ON YOUR DEVICE. ONLY THE APK WORKS AND GAINS TEMPORARY ROOT SHELL.<br>
The apk provided comes from [here](https://mega.nz/folder/3iRAHRJT#aYN4kce3c-QZlty4D_wZ7w) <br>
Source code of those apk: https://gitlab.com/vanshsantoshi/DirtyCloneAndroid (trust me bro)<br>
Apk was tested on a Google Pixel 4 with locked bootloader (thanks to a certain V carrier) and confirmed getting temporary root shell (NOT Magisk root)<br>
BIG NOTE: THIS IS UNTESTED AND MIGHT NOT WORK.<br>
How to use:<br>
1: Install Magisk with the apk provided<br>
2: Push live_setup_safe.sh, magisk, magiskpolicy, busybox into the phone:<br>
adb shell mkdir -p /data/local/tmp/magisk<br>
adb push magisk magiskpolicy busybox /data/local/tmp/magisk/<br>
adb push live_setup_safe.sh /data/local/tmp/magisk/<br>
adb shell chmod 755 /data/local/tmp/magisk/*<br>
Optional:<br>
adb push magiskinit util_functions.sh /data/local/tmp/magisk/<br>
3: Gains temproot shell via the apk provided.<br>
4: Runs a dry check, after confirmed everything runs fine then run the script:<br>
Check:<br>
nsenter -t 1 -m -- /system/bin/sh /data/local/tmp/magisk/live_setup_safe.sh check <br>
Active:<br>
nsenter -t 1 -m -- /system/bin/sh /data/local/tmp/magisk/live_setup_safe.sh<br>
5: Force stop Magisk, then reopen it. You should see that Magisk is running.

BIG NOTE: THIS IS UNTESTED AND MIGHT NOT WORK.
