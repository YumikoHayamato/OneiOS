//! `phone vm-boot`'s host-side switches of 2026-12-03 (agent/host). As take23.rs: each is text put into the script
//! boot_script_with made, at a line this file finds in it (the boot is refused when it does not find it). Without their
//! options the script is the one it was, but for the audio route's lines of 1 (an Image with the sound card).
//!
//! 1. The audio route (always, an Image with the sound card). run-v19 (2026-12-03): iOS played, the owner heard nothing at
//!    any volume. crosvm.log: `host audio endpoint (by id) opened on device 31`; every session with sound before it (22 of
//!    them since take18) says `device 3`, the speaker (22 is the microphone). The guest's `virtio-snd 38729 tx periods,
//!    2103 dropped (host behind)` (0 in every session before) says the output crosvm wrote to was not a running device.
//!    Android's media route was another output when One UI stopped: one that lives in One UI's framework (Bluetooth,
//!    inferred), which the stop takes away without the audio server being told. So run.txt now says, before crosvm starts,
//!    which outputs Android's audio policy has connected and the speaker's id (`dumpsys media.audio_policy`, read only: the
//!    audio server's, there with One UI stopped too), and, once crosvm opened its endpoint, on which device it plays.
//! 2. `--audio-speaker` / `--audio-device ID`: crosvm's card pinned to the speaker (crosvm's
//!    `output_device_config=[[device_id=N]]`: AAudio's setDeviceId), whatever Android routes media to.
//! 3. `--audio-underrun MODE`: what crosvm plays for a period the guest queued late (crosvm's `underrun=`; both the
//!    package's f7c6ce8 and take18b's da647254c take it): silence, as before, or the last audio carried on.
//! 4. `--audio-performance MODE` (with `--crosvm FILE` only): take18b's crosvm opens its output for power saving unless the
//!    endpoint names another mode (Droid-VM 13abbc1); the endpoint's name carries it (`host_device=NAME#performance=MODE`
//!    with a `device_table`).
//! 5. `--haptic-native`: `bridgectl serve` on the vibrator HAL with the native impacts (runtime/bridges/haptics).
//! 6. `--video-decoder-backend WHO` (with `--crosvm FILE` only): who decodes behind crosvm's virtio-media decoder.
//! 7. `--crosvm-arg WORD`: words for crosvm's command line as they are (A/B of an option this tool has no switch for).
use anyhow::{bail, Result};

/// vm-boot's host-side switches (vmboot::Options::host).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Opts {
    /// --audio-underrun silence|repeat|wsola|lpc (None: crosvm's own, silence)
    pub audio_underrun: Option<String>,
    /// --audio-speaker: the card pinned to the speaker's id, read on the phone
    pub audio_speaker: bool,
    /// --audio-device ID: the card pinned to this Android device id
    pub audio_device: Option<u32>,
    /// --audio-performance none|power_saving|low_latency (a crosvm of --crosvm FILE)
    pub audio_performance: Option<String>,
    /// --haptic-native: the bridge's haptics on the vibrator HAL, with its predefined effects for iOS's short taps
    pub haptic_native: bool,
    /// --video-decoder-backend mediacodec|auto|msm-vidc (a crosvm of --crosvm FILE)
    pub video_backend: Option<String>,
    /// --crosvm-arg WORD, repeatable
    pub crosvm_args: Vec<String>,
}

/// What `apply` must know of the session beside the options.
#[derive(Clone, Copy, Debug)]
pub struct Session {
    /// --crosvm FILE: not the package's crosvm (f7c6ce8 refuses the keys of take18b's)
    pub crosvm_named: bool,
    /// The Image has the sound card (its .disks' `audio`): the script has crosvm's --virtio-snd
    pub audio: bool,
    /// The Image has the bridge channel and its haptics are served (`bridge`, no --no-haptics)
    pub haptics: bool,
    /// crosvm gets its virtio-media decoder (`media` and --video-decoder)
    pub decoder: bool,
}

pub const UNDERRUN: [&str; 4] = ["silence", "repeat", "wsola", "lpc"];
pub const PERFORMANCE: [&str; 3] = ["none", "power_saving", "low_latency"];
pub const VIDEO_BACKEND: [&str; 3] = ["mediacodec", "auto", "msm-vidc"];

/// crosvm's sound card in the script (boot_script_with: `d.audio`), up to its `capture=` value.
const SND: &str = " \\\n  --virtio-snd backend=aaudio,capture=";
/// crosvm's video decoder in the script (boot_script_with: `--video-decoder`), up to its uid.
const MEDIA: &str = " \\\n  --virtio-media kind=decoder,uid=";
/// The script's line before its rounds of the VM: One UI is stopped by then in a takeover, crosvm not started yet.
const BEFORE_ROUNDS: &str = "\nel=0; round=0\n";
/// `bridgectl serve`'s start (BRIDGE_START, after take23::apply_haptic_min's prefix).
const SERVE: &str = "$D/bridgectl serve $D/bridge.sock ";
/// The option before the devices' (boot_script_with's crosvm line).
const FDT: &str = " \\\n  --dump-device-tree-blob $D/fdt.dtb";
/// The body's first line of the script's wait for the VM's end (one a round; take23::around_wait finds the same loop).
const WAIT: &str = "kill -0 $pid 2>/dev/null; do sleep 1; el=$((el + 1))\n";
/// After the VM's end, each round.
const WAIT_END: &str = "wait $pid; rc=$?\n";

/// Before crosvm starts: Android's connected outputs and the speaker's id, as its audio policy states them (the lines of
/// `Available output devices`: `Port ID: 3; "tag"; {AUDIO_DEVICE_OUT_SPEAKER, @:}`), and `audio_where`, which says on which
/// device crosvm's endpoint was opened (crosvm.log) and how often it was lost. `apin` is the id the card is pinned to
/// (PIN), empty for Android's own routing. Nothing is written but the endpoint table of --audio-performance.
const ROUTE: &str = r#"
# the audio route (run-v19: every sound of iOS went to an output One UI had left connected): Android's outputs and the
# speaker's id, read only (the audio server's own dump: it is there with One UI stopped too)
spk=; aouts=; apin=; aud_n=0; aud_said=
ap=$(timeout 10 dumpsys media.audio_policy 2>/dev/null </dev/null | sed -n '/Available output devices/,/Available input devices/p')
aouts=$(echo "$ap" | sed -n 's/.*Port ID: \([0-9][0-9]*\);.*{\(AUDIO_DEVICE_OUT_[A-Z0-9_]*\).*/\2=\1/p' | tr '\n' ' ')
spk=$(echo "$ap" | sed -n 's/.*Port ID: \([0-9][0-9]*\);.*{AUDIO_DEVICE_OUT_SPEAKER[,}].*/\1/p' | head -n 1)
ap=
echo "audio: Android's outputs (type=id): ${aouts:-not read}; the speaker's id: ${spk:-not read}"
case "$aouts" in *BLUETOOTH*|*BLE_*|*HEARING_AID*|*REMOTE_SUBMIX*)
  echo "audio: WARNING: an output of One UI's framework is connected (Bluetooth, a cast): Android plays media there, and with One UI stopped it is gone. iOS is silent unless the card is pinned to the speaker (--audio-speaker) or that output is disconnected before the session" ;;
esac
{PIN}audio_where() {
  auds=$(grep -a -o 'opened on device [0-9]*' $D/crosvm.log 2>/dev/null | grep -o '[0-9]*$' | sort -u | tr '\n' ' ')
  [ -n "$auds" ] || return 0
  lost=$(grep -a -c 'host audio endpoint.* lost (' $D/crosvm.log 2>/dev/null)
  if [ -z "$spk" ]; then echo "audio: $1crosvm's card is on Android's device(s) $auds(the speaker's id was not read); endpoint lost ${lost:-0} time(s)"
  else case " $auds" in
    *" $spk "*) echo "audio: $1crosvm's card plays on the speaker (Android's devices opened: $auds; $spk is the speaker); endpoint lost ${lost:-0} time(s)" ;;
    *) echo "audio: WARNING: $1crosvm's card plays on Android's device(s) $auds, NOT the speaker ($spk): iOS's sound goes there (outputs: $aouts); endpoint lost ${lost:-0} time(s)" ;;
  esac; fi
}
"#;

/// In the wait for the VM's end, every 5 s until said: `audio_where`, 10 to 15 s after crosvm's first endpoint (the
/// microphone's, when the guest opens one, is there by then: take16's came 10 s after the output's).
const WHERE: &str = "  if [ -z \"$aud_said\" ] && [ $((el % 5)) = 0 ] && grep -a -q 'opened on device' $D/crosvm.log 2>/dev/null; then\n    \
    aud_n=$((aud_n + 1)); if [ $aud_n -ge 3 ]; then aud_said=1; audio_where \"\"; fi\n  fi\n";

/// The keys `apply` adds to crosvm's `--virtio-snd`, and the lines of ROUTE's {PIN}.
fn audio_parts(o: &Opts) -> (String, String) {
    let mut keys = String::new();
    let mut pin = String::new();
    if let Some(mode) = &o.audio_underrun {
        keys += &format!(",underrun={mode}");
    }
    if let Some(id) = o.audio_device {
        pin += &format!("apin={id}; echo \"audio: crosvm's card is pinned to Android's device {id} (--audio-device)\"\n");
    } else if o.audio_speaker {
        pin += "apin=$spk\nif [ -n \"$apin\" ]; then echo \"audio: crosvm's card is pinned to the speaker, Android's device $apin (--audio-speaker)\"; \
                else echo \"audio: --audio-speaker: the speaker's id was not read: crosvm follows Android's routing (--audio-device ID names it)\"; fi\n";
    }
    match &o.audio_performance {
        // the endpoint by name: `speaker` is in the table only when the card is pinned, any other name follows Android's routing
        Some(mode) => {
            pin += "rm -f $D/audio.devices; : > $D/audio.devices\n[ -z \"$apin\" ] || printf '%s\\tout\\tspeaker\\n' \"$apin\" > $D/audio.devices\n";
            keys += &format!(",device_table=$D/audio.devices',output_device_config=[[host_device=speaker#performance={mode}]]'");
        }
        None if o.audio_device.is_some() || o.audio_speaker => keys += "${apin:+,output_device_config=[[device_id=$apin]]}",
        None => {}
    }
    (keys, pin)
}

/// A word of --crosvm-arg: letters, digits and `_ . , : = / [ ] # + @ % -`, not starting with `#` (the script's line is
/// not quoted, and runs with globbing off).
fn word_ok(w: &str) -> bool {
    !w.is_empty() && !w.starts_with('#') && w.bytes().all(|b| b.is_ascii_alphanumeric() || b"_.,:=/[]#+@%-".contains(&b))
}

/// The options against each other and against the session, before anything is pushed.
pub fn check(o: &Opts, s: &Session) -> Result<()> {
    let one_of = |what: &str, v: &Option<String>, set: &[&str]| -> Result<()> {
        match v {
            Some(v) if !set.contains(&v.as_str()) => bail!("{what} {v}: one of {}", set.join(", ")),
            _ => Ok(()),
        }
    };
    one_of("--audio-underrun", &o.audio_underrun, &UNDERRUN)?;
    one_of("--audio-performance", &o.audio_performance, &PERFORMANCE)?;
    one_of("--video-decoder-backend", &o.video_backend, &VIDEO_BACKEND)?;
    if o.audio_speaker && o.audio_device.is_some() {
        bail!("--audio-speaker and --audio-device: one of them (the speaker's id read on the phone, or the id named)");
    }
    if o.audio_device == Some(0) {
        bail!("--audio-device 0: 0 is Android's own routing (leave the option out)");
    }
    if o.audio_performance.is_some() && !s.crosvm_named {
        bail!("--audio-performance: the package's crosvm (f7c6ce8) knows no performance mode; with --crosvm FILE (take18b's)");
    }
    if o.video_backend.is_some() && !s.crosvm_named {
        bail!("--video-decoder-backend: the package's crosvm (f7c6ce8) refuses the key; with --crosvm FILE (take18b's)");
    }
    if let Some(w) = o.crosvm_args.iter().find(|w| !word_ok(w)) {
        bail!("--crosvm-arg {w}: letters, digits and _ . , : = / [ ] # + @ % - only, not starting with #");
    }
    if wants_audio(o) && !s.audio {
        bail!("--audio-underrun, --audio-speaker, --audio-device and --audio-performance are for an Image with the sound card (xnuloader-crosvm --audio)");
    }
    if o.haptic_native && !s.haptics {
        bail!("--haptic-native is for an Image with the bridge channel (xnuloader-crosvm --bridge), without --no-haptics");
    }
    if o.video_backend.is_some() && !s.decoder {
        bail!("--video-decoder-backend is for --video-decoder (crosvm's virtio-media decoder, an Image of xnuloader-crosvm --media)");
    }
    Ok(())
}

fn wants_audio(o: &Opts) -> bool {
    o.audio_underrun.is_some() || o.audio_speaker || o.audio_device.is_some() || o.audio_performance.is_some()
}

/// The script with the switches (check first). `one` finds each line once, as take23's.
pub fn apply(script: &str, o: &Opts, s: &Session) -> Result<String> {
    check(o, s)?;
    let count = |text: &str, what: &str| text.matches(what).count();
    let mut text = script.to_string();
    if count(&text, SND) != usize::from(s.audio) || count(&text, SERVE) < usize::from(s.haptics) || count(&text, MEDIA) != usize::from(s.decoder) {
        bail!("hostsw: the boot script has not the sound card, the bridge or the decoder the Image's list names");
    }
    if s.audio {
        let (keys, pin) = audio_parts(o);
        if count(&text, BEFORE_ROUNDS) != 1 || count(&text, WAIT) != 1 || count(&text, WAIT_END) != 1 {
            bail!("hostsw: the boot script has not its one line before the VM's rounds, its one wait for the VM's end and its one `wait $pid`");
        }
        // the keys at the end of the card's option (its line ends at the next continuation)
        let at = text.find(SND).expect("counted");
        let line_end = at + SND.len() + text[at + SND.len()..].find(" \\\n").ok_or_else(|| anyhow::anyhow!("hostsw: the sound card's line has no end"))?;
        text.insert_str(line_end, &keys);
        text = text.replace(BEFORE_ROUNDS, &format!("{}{BEFORE_ROUNDS}", ROUTE.replace("{PIN}", &pin).trim_end_matches('\n')));
        text = text.replace(WAIT, &format!("{WAIT}{WHERE}"));
        text = text.replace(WAIT_END, &format!("{WAIT_END}audio_where \"at the round's end: \"\n"));
    }
    if o.haptic_native {
        if count(&text, SERVE) != 1 || text.contains(" --no-haptics ") {
            bail!("hostsw: the boot script has not its one `bridgectl serve` with the haptics");
        }
        // the HAL's back end for the haptics (its fallback is the motor's own device, as before), and the opt-in of the impacts
        text = text.replace(SERVE, &format!("ONEIOS_HW_BACKEND_HAPTICS=treble ONEIOS_HW_FALLBACK=1 ONEIOS_HAPTIC_NATIVE_IMPACTS=1 {SERVE}"));
    }
    if let Some(who) = &o.video_backend {
        let at = text.find(MEDIA).expect("counted");
        let line_end = at + MEDIA.len() + text[at + MEDIA.len()..].find(" \\\n").ok_or_else(|| anyhow::anyhow!("hostsw: the decoder's line has no end"))?;
        text.insert_str(line_end, &format!(",backend={who}"));
    }
    if !o.crosvm_args.is_empty() {
        if count(&text, FDT) != 1 {
            bail!("hostsw: the boot script has not its one --dump-device-tree-blob");
        }
        text = text.replace(FDT, &format!("{FDT} \\\n  {}", o.crosvm_args.join(" ")));
    }
    Ok(text)
}

/// What vm-boot says of the switches before the boot, one line each.
pub fn lines(o: &Opts) -> Vec<String> {
    let mut l = Vec::new();
    if let Some(m) = &o.audio_underrun {
        l.push(format!("vm-boot: --audio-underrun {m}: what crosvm plays for a period iOS queued late (crosvm's underrun=)"));
    }
    if let Some(id) = o.audio_device {
        l.push(format!("vm-boot: --audio-device {id}: crosvm's sound card pinned to Android's device {id}, whatever Android routes media to"));
    } else if o.audio_speaker {
        l.push("vm-boot: --audio-speaker: crosvm's sound card pinned to the phone's speaker (its id read on the phone; run.txt's `audio:` lines)".into());
    }
    if let Some(m) = &o.audio_performance {
        l.push(format!("vm-boot: --audio-performance {m}: the output's AAudio performance mode (take18b's crosvm: power saving unless named)"));
    }
    if o.haptic_native {
        l.push("vm-boot: --haptic-native: the bridge's haptics on the vibrator HAL (the motor's own device when the HAL is not there), iOS's short taps as its predefined effects when the Image has oneios_native_impacts=1 (bridge.txt: `native impacts enabled`)".into());
    }
    if let Some(w) = &o.video_backend {
        l.push(format!("vm-boot: --video-decoder-backend {w}: who decodes behind crosvm's virtio-media decoder"));
    }
    if !o.crosvm_args.is_empty() {
        l.push(format!("vm-boot: --crosvm-arg: crosvm also gets: {}", o.crosvm_args.join(" ")));
    }
    l
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::vmboot::{boot_script_with, parse_disks, Label, Tuning};

    /// take22's Images' .disks (the GPU's scanout, the sound card, the Wi-Fi, the bridge) and, with MEDIA, the decoder's pool.
    fn script(media: bool, t: &Tuning) -> String {
        let text = format!(
            "swiotlb-mib 32\npool 0x19d800000\nstore /data/local/tmp/oneios-vmboot/data.img 16\nfb 0 4492800 720 1560 2880 4505600\ninput touch\n\
             gpu 00:0c.0 8 0x19f800000\nscanout 720 1560 120\naudio\nwifi\nbridge\n{}\
             block 10359930880 path=/data/local/tmp/oneios/image/os.img,ro=true,id=os,pci-address=00:02.0\n\
             block - path=/data/local/tmp/oneios-vmboot/data.img,ro=false,id=data,pci-address=00:06.0\n",
            if media { "media 192 0x1d0000000\n" } else { "" }
        );
        let d = parse_disks(&text).unwrap();
        let l = Label { ram: 4608, cpus: 6, swiotlb: 32, shared: true, gpu: true };
        crate::take23::apply_haptic_min(&boot_script_with(&l, 3600, true, "ab12", Some(&d), false, false, t), 150)
    }
    fn takeover() -> Tuning {
        Tuning { takeover: true, gpu_cap_lift: true, touch_boost: true, ..Tuning::DEFAULT }
    }
    /// The session of `script`'s Image: the sound card and the bridge; the decoder's device with DECODER.
    const S: Session = Session { crosvm_named: false, audio: true, haptics: true, decoder: false };
    const NAMED: Session = Session { crosvm_named: true, ..S };
    const NO_AUDIO: Session = Session { audio: false, haptics: false, ..S };
    /// A shared-RAM Image with its disks and nothing else, plus LINES.
    fn bare(lines: &str) -> String {
        let d = parse_disks(&format!("swiotlb-mib 32\npool 0x19d800000\nstore /data/local/tmp/oneios-vmboot/data.img 16\n{lines}\
            block - path=/data/local/tmp/oneios-vmboot/data.img,ro=false,id=data,pci-address=00:06.0\n")).unwrap();
        boot_script_with(&Label { ram: 1024, cpus: 2, swiotlb: 32, shared: true, gpu: false }, 3600, true, "ab12", Some(&d), false, false, &Tuning::DEFAULT)
    }

    #[test]
    fn without_options_only_the_audio_routes_lines_are_added() {
        let plain = script(false, &takeover());
        let s = apply(&plain, &Opts::default(), &S).unwrap();
        // crosvm's command is the one it was
        let cmd = |t: &str| t[t.find("$C --log-level info run").unwrap()..t.find("pid=$!\n").unwrap()].to_string();
        assert_eq!(cmd(&plain), cmd(&s));
        assert!(s.contains(" \\\n  --virtio-snd backend=aaudio,capture=false \\\n"));
        // the route is read once One UI is stopped and before the rounds; the endpoint is said in the wait and at each round's end
        let at = |x: &str| s.find(x).unwrap_or_else(|| panic!("{x}"));
        assert!(at("takeover: One UI is down while the VM runs") < at("dumpsys media.audio_policy"));
        assert!(at("dumpsys media.audio_policy") < at("\nel=0; round=0\n") && at("\nel=0; round=0\n") < at("$C --log-level info run"));
        assert!(at("do sleep 1; el=$((el + 1))\n  if [ -z \"$aud_said\" ]") < at("how=itself\n"));
        assert!(s.contains("wait $pid; rc=$?\naudio_where \"at the round's end: \"\n"));
        assert_eq!(s.matches("dumpsys media.audio_policy").count(), 1);
        // every line the script had is still there, in order
        let mut rest = s.as_str();
        for l in plain.lines() {
            let i = rest.find(l).unwrap_or_else(|| panic!("lost: {l}"));
            rest = &rest[i + l.len()..];
        }
        // no sound card: nothing at all
        let none = bare("");
        assert_eq!(apply(&none, &Opts::default(), &NO_AUDIO).unwrap(), none);
        assert!(apply(&none, &Opts { audio_speaker: true, ..Default::default() }, &NO_AUDIO).unwrap_err().to_string().contains("sound card"));
        // a session that does not fit the script is refused, not half done
        assert!(apply(&none, &Opts::default(), &S).unwrap_err().to_string().contains("hostsw:"));
    }

    #[test]
    fn the_sound_cards_keys_follow_the_options() {
        let plain = script(false, &takeover());
        let with = |o: Opts, s: &Session| apply(&plain, &o, s).unwrap();
        let s = with(Opts { audio_underrun: Some("repeat".into()), ..Default::default() }, &S);
        assert!(s.contains(" \\\n  --virtio-snd backend=aaudio,capture=false,underrun=repeat \\\n"));
        let s = with(Opts { audio_speaker: true, ..Default::default() }, &S);
        assert!(s.contains(" \\\n  --virtio-snd backend=aaudio,capture=false${apin:+,output_device_config=[[device_id=$apin]]} \\\n"));
        assert!(s.contains("\napin=$spk\n") && s.contains("the speaker's id was not read: crosvm follows Android's routing"));
        let s = with(Opts { audio_device: Some(3), audio_underrun: Some("wsola".into()), ..Default::default() }, &S);
        assert!(s.contains(",capture=false,underrun=wsola${apin:+,output_device_config=[[device_id=$apin]]} \\\n") && s.contains("\napin=3; echo "));
        // the keys come after the uid of --audio-uid
        let uid = script(false, &Tuning { audio_uid: Some(2000), ..takeover() });
        let s = apply(&uid, &Opts { audio_underrun: Some("lpc".into()), ..Default::default() }, &S).unwrap();
        assert!(s.contains(" \\\n  --virtio-snd backend=aaudio,capture=false,uid=2000,underrun=lpc \\\n"));
        // the performance mode: the endpoint by name, its table written by the script, the pin through the table
        let s = with(Opts { audio_performance: Some("low_latency".into()), audio_speaker: true, ..Default::default() }, &NAMED);
        assert!(s.contains(",capture=false,device_table=$D/audio.devices',output_device_config=[[host_device=speaker#performance=low_latency]]' \\\n"));
        assert!(s.contains("[ -z \"$apin\" ] || printf '%s\\tout\\tspeaker\\n' \"$apin\" > $D/audio.devices\n") && !s.contains("device_id="));
        // refused: a word crosvm does not know, both pins, a mode with the package's crosvm
        let bad = |o: Opts, s: &Session| apply(&plain, &o, s).unwrap_err().to_string();
        assert!(bad(Opts { audio_underrun: Some("hold".into()), ..Default::default() }, &S).contains("silence, repeat, wsola, lpc"));
        assert!(bad(Opts { audio_speaker: true, audio_device: Some(3), ..Default::default() }, &S).contains("one of them"));
        assert!(bad(Opts { audio_device: Some(0), ..Default::default() }, &S).contains("own routing"));
        assert!(bad(Opts { audio_performance: Some("low_latency".into()), ..Default::default() }, &S).contains("--crosvm FILE"));
        assert!(bad(Opts { audio_performance: Some("fast".into()), ..Default::default() }, &NAMED).contains("none, power_saving, low_latency"));
    }

    /// The route's lines run by sh against a stand-in dumpsys and crosvm.log: what run.txt would say.
    #[test]
    fn the_audio_route_is_read_and_said() {
        let dir = std::env::temp_dir().join(format!("oneios-hostsw-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let run = |o: &Opts, policy: &str, log: &str| -> String {
            std::fs::write(dir.join("policy.txt"), policy).unwrap();
            std::fs::write(dir.join("crosvm.log"), log).unwrap();
            let (_, pin) = audio_parts(o);
            let body = format!(
                "D={d}\ntimeout() {{ shift; \"$@\"; }}\ndumpsys() {{ cat $D/policy.txt; }}\n{}\nel=0\n{WHERE}el=5\n{WHERE}el=10\n{WHERE}el=15\n{WHERE}audio_where \"at the round's end: \"\necho \"apin=[$apin]\"\n[ ! -e $D/audio.devices ] || {{ echo table:; cat $D/audio.devices; }}\n",
                ROUTE.replace("{PIN}", &pin),
                d = dir.display()
            );
            let out = std::process::Command::new("sh").arg("-c").arg(&body).output().unwrap();
            assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
            String::from_utf8_lossy(&out.stdout).into_owned()
        };
        let speaker = " Available output devices (2):\n  1. Port ID: 2; \"\" {AUDIO_DEVICE_OUT_EARPIECE, @:}\n  2. Port ID: 3; \"Speaker\"; {AUDIO_DEVICE_OUT_SPEAKER, @:}\n   Encapsulation modes: 0\n Available input devices (1):\n  1. Port ID: 22; {AUDIO_DEVICE_IN_BUILTIN_MIC, @:bottom}\n Hardware modules:\n  {AUDIO_DEVICE_OUT_BLUETOOTH_A2DP declared}\n";
        let bt = speaker.replace(" Available input", "  3. Port ID: 31; \"\"; {AUDIO_DEVICE_OUT_BLUETOOTH_A2DP, @:AA:BB:CC}\n  4. Port ID: 9; {AUDIO_DEVICE_OUT_SPEAKER_SAFE, @:}\n Available input");
        let on3 = "[x INFO crosvm] host audio endpoint (by id) opened on device 3\n[x INFO] host audio endpoint (by id) opened on device 22\n";
        let on31 = "[x INFO crosvm] host audio endpoint (by id) opened on device 31\n[x WARN] host audio endpoint (platform routing) lost (write failed); continuing in silence\n";
        // the take sessions: the speaker, the microphone beside it
        let out = run(&Opts::default(), speaker, on3);
        assert!(out.contains("audio: Android's outputs (type=id): AUDIO_DEVICE_OUT_EARPIECE=2 AUDIO_DEVICE_OUT_SPEAKER=3 ; the speaker's id: 3\n"), "{out}");
        assert!(!out.contains("WARNING") && out.contains("apin=[]"), "{out}");
        assert_eq!(out.matches("audio: crosvm's card plays on the speaker (Android's devices opened: 22 3 ; 3 is the speaker); endpoint lost 0 time(s)\n").count(), 1, "{out}");
        assert!(out.contains("audio: at the round's end: crosvm's card plays on the speaker"), "{out}");
        // run-v19: an output of One UI's framework is the route, and crosvm's endpoint is on it
        let out = run(&Opts::default(), &bt, on31);
        assert!(out.contains("AUDIO_DEVICE_OUT_BLUETOOTH_A2DP=31") && out.contains("the speaker's id: 3\n"), "{out}");
        assert!(out.contains("audio: WARNING: an output of One UI's framework is connected"), "{out}");
        assert!(out.contains("audio: WARNING: crosvm's card plays on Android's device(s) 31 , NOT the speaker (3)") && out.contains("endpoint lost 1 time(s)"), "{out}");
        // --audio-speaker pins to the id read; --audio-device to the one named; nothing read, nothing pinned
        assert!(run(&Opts { audio_speaker: true, ..Default::default() }, &bt, on3).contains("apin=[3]"));
        assert!(run(&Opts { audio_device: Some(7), ..Default::default() }, &bt, on3).contains("apin=[7]"));
        let out = run(&Opts { audio_speaker: true, ..Default::default() }, "no such service\n", on3);
        assert!(out.contains("Android's outputs (type=id): not read; the speaker's id: not read") && out.contains("apin=[]"), "{out}");
        assert!(out.contains("--audio-speaker: the speaker's id was not read") && out.contains("(the speaker's id was not read); endpoint lost 0"), "{out}");
        // no endpoint opened (iOS played nothing): no line
        assert!(!run(&Opts::default(), speaker, "").contains("crosvm's card"));
        // the performance mode's table: the speaker's line only when pinned
        let out = run(&Opts { audio_performance: Some("none".into()), audio_speaker: true, ..Default::default() }, speaker, on3);
        assert!(out.ends_with("table:\n3\tout\tspeaker\n"), "{out}");
        let out = run(&Opts { audio_performance: Some("none".into()), ..Default::default() }, speaker, on3);
        assert!(out.ends_with("table:\n"), "{out}");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn the_bridge_the_decoder_and_crosvms_own_words() {
        let plain = script(true, &Tuning { video_decoder: Some(2000), ..takeover() });
        const S: Session = Session { decoder: true, ..super::tests::S };
        const NAMED: Session = Session { crosvm_named: true, ..S };
        // the haptics: the floor's prefix stays, the HAL's back end and the opt-in come with it
        let s = apply(&plain, &Opts { haptic_native: true, ..Default::default() }, &S).unwrap();
        assert!(s.contains("\n  ONEIOS_HAPTIC_MIN_INTENSITY=150 ONEIOS_HW_BACKEND_HAPTICS=treble ONEIOS_HW_FALLBACK=1 ONEIOS_HAPTIC_NATIVE_IMPACTS=1 $D/bridgectl serve $D/bridge.sock --wait 120 </dev/null"));
        // the decoder's back end, with a named crosvm only
        let s = apply(&plain, &Opts { video_backend: Some("msm-vidc".into()), ..Default::default() }, &NAMED).unwrap();
        assert!(s.contains(" \\\n  --virtio-media kind=decoder,uid=2000,backend=msm-vidc \\\n"));
        assert!(apply(&plain, &Opts { video_backend: Some("msm-vidc".into()), ..Default::default() }, &S).unwrap_err().to_string().contains("refuses the key"));
        let no_device = script(true, &takeover());
        let no = Session { decoder: false, ..NAMED };
        assert!(apply(&no_device, &Opts { video_backend: Some("auto".into()), ..Default::default() }, &no).unwrap_err().to_string().contains("--video-decoder"));
        // crosvm's own words: after the tree's option, before the devices'
        let s = apply(&plain, &Opts { crosvm_args: vec!["--mbi-spis".into(), "16".into()], ..Default::default() }, &NAMED).unwrap();
        assert!(s.contains(" \\\n  --dump-device-tree-blob $D/fdt.dtb \\\n  --mbi-spis 16 \\\n  --gpu backend=virglrenderer"));
        for w in ["a b", "$(id)", "`id`", "x;y", "#x", "a|b", "a>b", "", "a'b", "a\"b", "a*b", "~x", "a&b", "{a}"] {
            assert!(apply(&plain, &Opts { crosvm_args: vec![w.into()], ..Default::default() }, &S).is_err(), "{w}");
        }
        // a bridge that serves no haptics has none to move to the HAL
        let no = Session { haptics: false, decoder: false, ..S };
        assert!(apply(&bare("audio\n"), &Opts { haptic_native: true, ..Default::default() }, &no).unwrap_err().to_string().contains("--bridge"));
        // every switch at once: the script still parses
        let all = Opts { audio_underrun: Some("repeat".into()), audio_speaker: true, audio_device: None, audio_performance: Some("low_latency".into()), haptic_native: true,
                         video_backend: Some("auto".into()), crosvm_args: vec!["--mbi-spis".into(), "16".into()] };
        let s = apply(&plain, &all, &NAMED).unwrap();
        for sh in ["sh", "bash"] {
            let out = std::process::Command::new(sh).arg("-n").arg("-c").arg(&s).output().unwrap();
            assert!(out.status.success(), "{sh} -n: {}", String::from_utf8_lossy(&out.stderr));
        }
        assert_eq!(lines(&all).len(), 6);
        assert!(lines(&Opts::default()).is_empty());
    }
}
