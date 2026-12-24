/*
 * holebridge_tun_jni.c: JNI entry points for VPN mode's network stack
 * (tun/holebridge_tun.c). The Kotlin side is tech.loable.holebridge.vpn.TunNative.
 */

#include <jni.h>

#include "holebridge_tun.h"

JNIEXPORT jint JNICALL
Java_tech_loable_holebridge_vpn_TunNative_holebridgeTunStart (
    JNIEnv *env, jclass clazz, jint tunFd, jint socksPort, jint mtu)
{
    (void)env;
    (void)clazz;

    return holebridge_tun_start (tunFd, socksPort, mtu);
}

JNIEXPORT void JNICALL
Java_tech_loable_holebridge_vpn_TunNative_holebridgeTunStop (JNIEnv *env,
                                                                 jclass clazz)
{
    (void)env;
    (void)clazz;

    holebridge_tun_stop ();
}
