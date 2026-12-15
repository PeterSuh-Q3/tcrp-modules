#!/bin/bash
#
# install redpill tcrp modules
#

getvars() {
  TARGET_PLATFORM="$(uname -a | awk '{print $NF}' | cut -d '_' -f2)"
  LINUX_VER="$(uname -r | cut -d '+' -f1)"
  REVISION="$(uname -a | cut -d ' ' -f4)"
  # DSM major.minor (예: 7.3) — 모듈팩 tgz 파일명 정확 지정용 (glob * 배제)
  # productversion 은 "7.3.2" 처럼 micro 를 포함하므로 부적합 → major / minor 변수만 사용
  # VERSION 파일은 var="value" 형식이라 source(.) 로 안전하게 읽음
  DSM_VER=""
  _verfile=""
  for _vf in /etc.defaults/VERSION /etc/VERSION; do
    [ -f "${_vf}" ] && { _verfile="${_vf}"; break; }
  done
  if [ -z "${_verfile}" ]; then
    echo "<3>[TCRP] all-modules: VERSION file not found (/etc.defaults/VERSION, /etc/VERSION) - DSM_VER unset" > /dev/kmsg
  else
    major=""; minor=""
    . "${_verfile}"
    if [ -n "${major}" ] && [ -n "${minor}" ]; then
      DSM_VER="${major}.${minor}"
    else
      echo "<3>[TCRP] all-modules: cannot build DSM_VER from ${_verfile} (major='${major}' minor='${minor}')" > /dev/kmsg
    fi
  fi
}

# Detect display-class PCI devices without depending on lspci's
# human-readable output format. The optional root is used by local tests.
has_display_pci_vendor() {
  _wanted_vendor="${1}"
  _pci_root="${2:-/sys/bus/pci/devices}"
  for _pci_dev in "${_pci_root}"/*; do
    [ -r "${_pci_dev}/vendor" ] && [ -r "${_pci_dev}/class" ] || continue
    _pci_vendor="$(cat "${_pci_dev}/vendor" 2>/dev/null)"
    [ "${_pci_vendor}" = "${_wanted_vendor}" ] || continue
    _pci_class="$(cat "${_pci_dev}/class" 2>/dev/null)"
    case "${_pci_class}" in
      0x03????) return 0 ;;
    esac
  done
  return 1
}

# Extract the optional DRM companion pack for the active all-modules target.
# This is called from both IML and PML: PML's main module tree is pre-staged,
# but the separately packaged DRM modules still need to be overlaid at boot.
extract_all_modules_drm_pack() {
  DRMPACK=""
  _exact_drm="/exts/all-modules/${TARGET_PLATFORM}-${DSM_VER}-${LINUX_VER}-drm.tgz"
  if [ -n "${DSM_VER}" ] && [ -f "${_exact_drm}" ] && gunzip -t "${_exact_drm}" 2>/dev/null; then
    DRMPACK="${_exact_drm}"
  else
    for _cand in /exts/all-modules/*${TARGET_PLATFORM}*${LINUX_VER}-drm.tgz; do
      [ -f "${_cand}" ] || continue
      if gunzip -t "${_cand}" 2>/dev/null; then
        DRMPACK="${_cand}"
        break
      fi
      echo "<4>[TCRP] all-modules: corrupt drm pack skipped (${_cand})" > /dev/kmsg
    done
  fi

  [ -n "${DRMPACK}" ] || return 0
  echo "all-modules: extracting drm pack ${DRMPACK}"
  if ! tar -tzf "${DRMPACK}" 2>/dev/null | grep -qxE '(\./)?drm\.ko'; then
    echo "all-modules: DRM pack has no drm.ko; conflict handling disabled"
    return 1
  fi
  if ! (set -o pipefail; gunzip -c "${DRMPACK}" | tar xf - -C /lib/modules/ 2>/dev/null); then
    echo "<3>[TCRP] all-modules: drm pack extraction FAILED (${DRMPACK})" > /dev/kmsg
    return 1
  fi

  # Only the audited 4.4.302 combinations with an exact DSM-specific DRM pack
  # are eligible. Do not try to unload hdmi if it is already active, because
  # it may have consumers.
  [ "${LINUX_VER}" = "4.4.302" ] || return 0
  case "${DSM_VER}" in 7.2|7.3|7.4) ;; *) return 0 ;; esac
  case "${TARGET_PLATFORM}" in
    broadwell|broadwellnk|broadwellnkv2|broadwellntbap|denverton|purley|r1000|v1000) ;;
    *) return 0 ;;
  esac
  if [ "${DRMPACK}" != "${_exact_drm}" ]; then
    echo "all-modules: HDMI conflict handling skipped: no exact DSM DRM pack selected"
    return 0
  fi
  if grep -qE '^hdmi ' /proc/modules 2>/dev/null; then
    echo "all-modules: HDMI conflict handling skipped: hdmi already loaded; reboot required"
    return 0
  fi
  if [ -f /lib/modules/drm.ko ] && [ -f /lib/modules/hdmi.ko ]; then
    rm -f /lib/modules/hdmi.ko && echo "all-modules: removed conflicting hdmi.ko for exact DSM DRM pack"
  else
    echo "all-modules: HDMI conflict handling skipped: drm.ko or hdmi.ko absent"
  fi
}

# PML stages i915 firmware into the initrd at build time, while IML expands
# it here. Re-extract the same archive during the modules event in both modes
# so the active /lib/firmware tree is populated before any GPU driver loads.
extract_all_modules_i915_firmware() {
  [ -f /exts/all-modules/firmwarei915.tgz ] || return 0
  [ -d /lib/firmware ] || mkdir -p /lib/firmware
  gunzip -c /exts/all-modules/firmwarei915.tgz | tar xvf - -C /lib/firmware/ >/dev/null 2>&1 \
    || echo "Firmwarei915 extraction failed" >&2
}

# DSM/플랫폼/커널 조합 지문 계산 (BAK 유효성 판단용)
# 포맷: platform|kernel|productversion-buildnumber-smallfixnumber
# busybox ash 호환: md5sum/bash 불필요, local 미사용
get_dsm_fingerprint() {
  _fp_root="${1:-/tmpRoot}"
  _fp_vf="${_fp_root}/etc.defaults/VERSION"
  _fp_platform="$(uname -a | awk '{print $NF}' | cut -d '_' -f2)"
  _fp_kver="$(uname -r)"
  _fp_dsm="unknown"
  if [ -f "${_fp_vf}" ]; then
    _fp_pv="$(grep '^productversion=' "${_fp_vf}" | cut -d= -f2 | tr -d '"')"
    _fp_bn="$(grep '^buildnumber='    "${_fp_vf}" | cut -d= -f2 | tr -d '"')"
    _fp_sf="$(grep '^smallfixnumber=' "${_fp_vf}" | cut -d= -f2 | tr -d '"')"
    _fp_dsm="${_fp_pv}-${_fp_bn}-${_fp_sf}"
  fi
  echo "${_fp_platform}|${_fp_kver}|${_fp_dsm}"
}

iml_restore_log() {
  _restore_msg="[TCRP][IML-RESTORE] $*"
  echo "${_restore_msg}"
  echo "<4>${_restore_msg}" > /dev/kmsg 2>/dev/null || true
}

# Run depmod inside a staged DSM root. Some DSM roots ship kmod but omit the
# depmod compatibility symlink; provide it temporarily so kmod dispatches by
# argv[0], then remove it after the index has been generated.
run_pml_target_depmod() {
  local _depmod_root _depmod_path _depmod_alias _depmod_rc
  _depmod_root="${1:-/tmpRoot}"
  _depmod_path="/sbin/depmod"
  _depmod_alias=""
  DEPMOD_METHOD="target-depmod"

  if [ ! -x "${_depmod_root}/sbin/depmod" ]; then
    if [ -x "${_depmod_root}/usr/sbin/depmod" ]; then
      _depmod_path="/usr/sbin/depmod"
      DEPMOD_METHOD="target-usr-sbin-depmod"
    elif [ -x "${_depmod_root}/usr/bin/kmod" ] &&
         [ ! -e "${_depmod_root}/sbin/depmod" ] &&
         [ ! -L "${_depmod_root}/sbin/depmod" ]; then
      DEPMOD_METHOD="target-kmod-alias"
      mkdir -p "${_depmod_root}/sbin" || { DEPMOD_METHOD="alias-setup-failed"; return 1; }
      ln -s /usr/bin/kmod "${_depmod_root}/sbin/depmod" || { DEPMOD_METHOD="alias-setup-failed"; return 1; }
      _depmod_alias="${_depmod_root}/sbin/depmod"
    else
      echo "[TCRP] target depmod unavailable or alias path occupied: ${_depmod_root}/sbin/depmod" >&2
      DEPMOD_METHOD="unavailable"
      return 127
    fi
  fi

  chroot "${_depmod_root}" "${_depmod_path}" -a
  _depmod_rc=$?
  if [ -n "${_depmod_alias}" ] && ! rm -f "${_depmod_alias}"; then
    echo "[TCRP] temporary depmod alias cleanup failed: ${_depmod_alias}" >&2
  fi
  return "${_depmod_rc}"
}

read_version_field() {
  awk -F= -v key="$2" '$1 == key { gsub(/["\r]/, "", $2); print $2; exit }' "$1" 2>/dev/null
}

read_synoinfo_field() {
  awk -F= -v key="$2" '$1 == key { sub(/^[^=]*=/, ""); gsub(/["\r]/, ""); print; exit }' "$1" 2>/dev/null
}

# Restore only the original DSM module tree from the verified initrd hda1 archive.
restore_modules_from_hda1() {
  _root=/tmpRoot
  _bundle=/addons/hda1-smallfix
  _manifest="${_bundle}/manifest"
  _u0_archive="${_bundle}/U0.tar"
  _version_file="${_root}/etc.defaults/VERSION"
  _synoinfo="${_root}/etc.defaults/synoinfo.conf"
  _product="$(read_version_field "${_version_file}" productversion)"
  _build="$(read_version_field "${_version_file}" buildnumber)"
  _smallfix="$(read_version_field "${_version_file}" smallfixnumber)"
  _model="$(read_synoinfo_field "${_synoinfo}" upnpmodelname)"
  _unique="$(read_synoinfo_field "${_synoinfo}" unique)"
  _u0_stage="${_root}/tmp/.tcrp-hda1-U0.tar"
  _stage="${_root}/tmp/.tcrp-hda1-restore"
  _state="${_root}/tmp/.tcrp-hda1-restore.state"
  _target_link="$(chroot "${_root}" /usr/bin/readlink -f /lib/modules 2>/dev/null)"
  _target="${_root}${_target_link}"
  _rollback="${_target}.tcrp-rollback"
  _new="${_target}.tcrp-new"
  _list="${_root}/tmp/.tcrp-hda1-U0.list"
  _u0_hash=""

  iml_restore_log "START source=U0.tar target=/tmpRoot/lib/modules dsm=${_product}-${_build}-${_smallfix}"
  if [ -z "${_product}" ] || [ -z "${_build}" ] || [ -z "${_smallfix}" ] || [ -z "${_model}" ] || [ -z "${_unique}" ]; then
    iml_restore_log "ERROR code=VERSION_UNKNOWN archive DSM/model identity unavailable; restore skipped; BAK fallback disabled"
    return 1
  fi

  mkdir -p "${_root}/tmp" || return 1
  _base_release="$(awk -F= '$1 == "base" {print $2; exit}' "${_manifest}" 2>/dev/null)"
  _base_model="$(awk -F= '$1 == "model" {print $2; exit}' "${_manifest}" 2>/dev/null)"
  _base_unique="$(awk -F= '$1 == "unique" {print $2; exit}' "${_manifest}" 2>/dev/null)"
  _expected_u0_hash="$(awk -F= '$1 == "u0_sha256" {print $2; exit}' "${_manifest}" 2>/dev/null)"
  if [ ! -f "${_manifest}" ] || [ -z "${_base_release}" ] || [ -z "${_base_model}" ] || [ -z "${_base_unique}" ] || [ -z "${_expected_u0_hash}" ]; then
    iml_restore_log "ERROR code=U0_BUNDLE_MISSING U0 manifest identity or hash missing; restore skipped; BAK fallback disabled"
    return 1
  fi
  _base_product="${_base_release%-*}"
  _base_build="${_base_release##*-}"
  case "${_expected_u0_hash}" in *[!0-9a-fA-F]*|'')
    iml_restore_log "ERROR code=U0_BUNDLE_MISSING invalid U0 SHA-256 in manifest; restore skipped; BAK fallback disabled"
    return 1
    ;;
  esac
  if [ "${_product}-${_build}-${_model}-${_unique}" != "${_base_product}-${_base_build}-${_base_model}-${_base_unique}" ]; then
    iml_restore_log "ERROR code=VERSION_MISMATCH installed=${_product}-${_build}-${_smallfix}-${_model}-${_unique} base=${_base_release}-${_base_model}-${_base_unique}; restore skipped; BAK fallback disabled"
    return 1
  fi
  case "${_smallfix}" in ''|*[!0-9]*)
    iml_restore_log "ERROR code=VERSION_UNKNOWN invalid installed smallfixnumber '${_smallfix}'; restore skipped; BAK fallback disabled"
    return 1
  esac
  # Resolve /lib/modules inside DSM and reject paths outside its supported locations.
  case "${_target_link}" in /usr/lib/modules|/lib/modules) ;; *)
    iml_restore_log "ERROR stage=target invalid DSM /lib/modules target '${_target_link}'"
    return 1
  esac
  if ! grep -qx "platform=${TARGET_PLATFORM}" "${_manifest}" || ! grep -qx "artifact=U0-modules-only" "${_manifest}" || [ ! -s "${_u0_archive}" ]; then
    iml_restore_log "ERROR code=U0_BUNDLE_MISSING U0 module archive or identity mismatched; restore skipped; BAK fallback disabled"
    return 1
  fi
  cp -f "${_u0_archive}" "${_u0_stage}" || return 1
  _u0_hash="$(chroot "${_root}" /usr/bin/sha256sum /tmp/.tcrp-hda1-U0.tar 2>/dev/null | awk '{print $1}')"
  if [ -z "${_u0_hash}" ] || [ "${_u0_hash}" != "${_expected_u0_hash}" ]; then
    iml_restore_log "ERROR code=U0_HASH_MISMATCH U0 module archive SHA-256 mismatch; restore skipped; BAK fallback disabled"
    rm -f "${_u0_stage}"
    return 1
  fi
  rm -rf "${_stage}" "${_new}"
  mkdir -p "${_stage}" "${_new}" || { iml_restore_log "ERROR stage=prepare mkdir failed"; return 1; }
  chroot "${_root}" /usr/bin/tar -tf /tmp/.tcrp-hda1-U0.tar > "${_list}" 2>/dev/null || {
    iml_restore_log "ERROR stage=archive U0 tar listing failed"
    rm -f "${_u0_stage}"
    return 1
  }
  if awk '{p=$0; sub(/^\.\//,"",p); if (p ~ /^\// || p ~ /(^|\/)\.\.(\/|$)/) exit 1}' "${_list}"; then :; else
    iml_restore_log "ERROR stage=archive unsafe U0 archive path"
    rm -f "${_u0_stage}" "${_list}"
    return 1
  fi
  if ! awk '{p=$0; sub(/^\.\//,"",p); if (p !~ /^usr\/lib\/modules(\/|$)/ || p ~ /(^|\/)\.\.(\/|$)/) exit 1}' "${_list}"; then
    iml_restore_log "ERROR stage=archive U0 tar contains paths outside usr/lib/modules"
    rm -f "${_u0_stage}" "${_list}"
    return 1
  fi
  chroot "${_root}" /usr/bin/tar -xf /tmp/.tcrp-hda1-U0.tar -C /tmp/.tcrp-hda1-restore 2>/dev/null || {
    iml_restore_log "ERROR stage=extract U0 module tar extraction failed"
    rm -f "${_u0_stage}"
    return 1
  }
  if [ ! -d "${_stage}/usr/lib/modules" ] && [ -d "${_stage}/lib/modules" ]; then
    mkdir -p "${_stage}/usr/lib/modules" || return 1
    cp -a "${_stage}/lib/modules/." "${_stage}/usr/lib/modules/" || return 1
  fi
  [ -d "${_stage}/usr/lib/modules" ] || { iml_restore_log "ERROR stage=extract base module tree missing"; return 1; }

  _applied_updates="none"
  _actual_layer_hash="none"
  _actual_delete_hash="none"
  if [ "${_smallfix}" -gt 0 ]; then
    _layer="${_bundle}/U${_smallfix}.tar"
    _delete_file="${_bundle}/U${_smallfix}.delete"
    _layer_stage="/tmp/.tcrp-hda1-U${_smallfix}.tar"
    _delete_stage="/tmp/.tcrp-hda1-U${_smallfix}.delete"
    _expected_layer_hash="$(awk -v n="${_smallfix}" '$1 == ("update=" n) {for (i=2; i<=NF; i++) if ($i ~ /^sha256=/) {sub(/^sha256=/, "", $i); print $i; exit}}' "${_manifest}")"
    _expected_delete_hash="$(awk -v n="${_smallfix}" '$1 == ("update=" n) {for (i=2; i<=NF; i++) if ($i ~ /^delete_sha256=/) {sub(/^delete_sha256=/, "", $i); print $i; exit}}' "${_manifest}")"
    if [ ! -f "${_layer}" ] || [ ! -f "${_delete_file}" ] || \
       ! cp -f "${_layer}" "${_root}${_layer_stage}" || \
       ! cp -f "${_delete_file}" "${_root}${_delete_stage}"; then
      iml_restore_log "ERROR code=SMALLFIX_DELTA_MISSING exact U${_smallfix} delta or delete list is missing; restore skipped; BAK fallback disabled"
    rm -f "${_u0_stage}" "${_root}${_layer_stage}" "${_root}${_delete_stage}"
      return 1
    fi
    _actual_layer_hash="$(chroot "${_root}" /usr/bin/sha256sum "${_layer_stage}" 2>/dev/null | awk '{print $1}')"
    _actual_delete_hash="$(chroot "${_root}" /usr/bin/sha256sum "${_delete_stage}" 2>/dev/null | awk '{print $1}')"
    if [ -z "${_expected_layer_hash}" ] || [ "${_actual_layer_hash}" != "${_expected_layer_hash}" ] || \
       [ -z "${_expected_delete_hash}" ] || [ "${_actual_delete_hash}" != "${_expected_delete_hash}" ]; then
      iml_restore_log "ERROR code=SMALLFIX_DELTA_MISMATCH exact U${_smallfix} delta/delete list missing or SHA-256 mismatch; restore skipped; BAK fallback disabled"
      rm -f "${_u0_stage}" "${_root}${_layer_stage}" "${_root}${_delete_stage}"
      return 1
    fi
    _layer_listing="${_root}/tmp/.tcrp-hda1-U${_smallfix}.list"
    _delete_host_stage="${_root}${_delete_stage}"
    tar -tf "${_layer}" > "${_layer_listing}" 2>/dev/null || { iml_restore_log "ERROR stage=delta U${_smallfix} cannot be listed"; return 1; }
    if ! awk '{p=$0; sub(/^\.\//,"",p); if (p !~ /^usr\/lib\/modules(\/|$)/ || p ~ /(^|\/)\.\.(\/|$)/) exit 1}' "${_layer_listing}"; then
      iml_restore_log "ERROR stage=delta U${_smallfix} contains an unsafe or out-of-scope path"
      rm -f "${_u0_stage}" "${_layer_listing}"
      return 1
    fi
    if ! awk '{p=$0; sub(/^\.\//,"",p); if (p !~ /^usr\/lib\/modules(\/|$)/ || p ~ /(^|\/)\.\.(\/|$)/) exit 1}' "${_delete_file}"; then
      iml_restore_log "ERROR stage=delete U${_smallfix} contains an unsafe or out-of-scope path"
      rm -f "${_u0_stage}" "${_layer_listing}"
      return 1
    fi
    chroot "${_root}" /usr/bin/tar -xf "${_layer_stage}" -C /tmp/.tcrp-hda1-restore 2>/dev/null || {
      iml_restore_log "ERROR stage=delta U${_smallfix} extraction failed"
      rm -f "${_u0_stage}" "${_layer_listing}" "${_root}${_layer_stage}" "${_root}${_delete_stage}"
      return 1
    }
    while IFS= read -r _delete_path; do
      [ -n "${_delete_path}" ] || continue
      rm -f "${_stage}/${_delete_path}" || { iml_restore_log "ERROR stage=delete U${_smallfix} could not remove ${_delete_path}"; return 1; }
    done < "${_delete_host_stage}"
    _applied_updates="U${_smallfix}"
  fi
  cp -a "${_stage}/usr/lib/modules/." "${_new}/" || return 1
  [ -n "$(ls -A "${_new}" 2>/dev/null)" ] || { iml_restore_log "ERROR stage=snapshot selected module tree empty"; return 1; }

  # Recover interrupted previous swaps before starting another replacement.
  if [ -f "${_state}" ]; then
    if [ -d "${_rollback}" ]; then
      rm -rf "${_target}"
      mv "${_rollback}" "${_target}" || {
        iml_restore_log "ERROR stage=recovery previous swap rollback failed"
        return 1
      }
      iml_restore_log "INFO stage=recovery restored modules after interrupted prior swap"
    fi
    rm -f "${_state}"
  fi
  printf '%s\n' prepared > "${_state}" || return 1
  if [ -d "${_target}" ]; then mv "${_target}" "${_rollback}" || { rm -f "${_state}"; return 1; }; fi
  printf '%s\n' old-moved > "${_state}" || return 1
  if ! mv "${_new}" "${_target}"; then
    [ -d "${_rollback}" ] && mv "${_rollback}" "${_target}"
    iml_restore_log "ERROR stage=replace install failed; rollback attempted"
    return 1
  fi
  printf '%s\n' installed > "${_state}" || return 1
  [ -f "${_root}/lib/modules/modules.order" ] || : > "${_root}/lib/modules/modules.order"
  [ -f "${_root}/lib/modules/modules.builtin" ] || : > "${_root}/lib/modules/modules.builtin"
  if ! chroot "${_root}" /sbin/depmod -a 2>/dev/null; then
    rm -rf "${_target}"
    [ -d "${_rollback}" ] && mv "${_rollback}" "${_target}"
    iml_restore_log "ERROR stage=depmod failed; rollback attempted"
    return 1
  fi
  rm -rf "${_rollback}" "${_stage}"
  rm -f "${_state}" "${_u0_stage}" "${_list}" "${_root}/tmp/.tcrp-hda1-U"*.tar "${_root}/tmp/.tcrp-hda1-U"*.list "${_root}/tmp/.tcrp-hda1-U"*.delete
  rm -f "${PML_MARKER}"
  iml_restore_log "SUCCESS source=U0.tar target=/tmpRoot/lib/modules dsm=${_base_release}-${_smallfix} model=${_base_model} unique=${_base_unique} applied_updates=${_applied_updates:-none} u0_sha256=${_u0_hash} delta_sha256=${_actual_layer_hash:-none} delete_sha256=${_actual_delete_hash:-none} depmod=complete"
  return 0
}

getvars

if [ "${1}" = "modules" ]; then
  echo "all-modules - ${1}"
  [ -f "/addons/pml_on" ] && echo "/addons/pml_on file exists PML METHOD" || echo "/addons/pml_on file not exists IML METHOD"

  if [ ! -f "/addons/pml_on" ]; then
    # 모듈팩 tgz 선택: 1) DSM_VER 정확 지정 <platform>-<DSM_VER>-<LINUX_VER>.tgz 우선
    #                  2) 실패 시 glob 폴백 - 단 '유효한 gzip'만 채택(손상본 invalid magic 회피)
    MODPACK=""
    _exact="/exts/all-modules/${TARGET_PLATFORM}-${DSM_VER}-${LINUX_VER}.tgz"
    if [ -n "${DSM_VER}" ] && [ -f "${_exact}" ] && gunzip -t "${_exact}" 2>/dev/null; then
      MODPACK="${_exact}"
    else
      for _cand in /exts/all-modules/*${TARGET_PLATFORM}*${LINUX_VER}.tgz; do
        [ -f "${_cand}" ] || continue
        if gunzip -t "${_cand}" 2>/dev/null; then
          MODPACK="${_cand}"; break
        fi
        echo "<4>[TCRP] all-modules: corrupt pack skipped (${_cand})" > /dev/kmsg
      done
    fi
    if [ -z "${MODPACK}" ]; then
      echo "<3>[TCRP] all-modules: no valid module pack (platform=${TARGET_PLATFORM} dsm=${DSM_VER} kver=${LINUX_VER}) - /lib/modules will be empty" > /dev/kmsg
    else
      echo "all-modules: extracting ${MODPACK}"
      if ! gunzip -c "${MODPACK}" | tar xf - -C /lib/modules/ 2>/dev/null; then
        echo "<3>[TCRP] all-modules: extraction FAILED (${MODPACK})" > /dev/kmsg
      fi
    fi

    # IML expands its main archive here; overlay the optional DRM companion
    # before depmod and driver preloads below.
    extract_all_modules_drm_pack
    extract_all_modules_i915_firmware

    # A detour build overlays its verified companion pack after the regular
    # modules. Ordinary PML has no marker and never enters this branch.
    if [ -f /addons/detourbmi2.pack ]; then
      echo "<3>[TCRP] detour pack marker found without PML mode" > /dev/kmsg
      exit 1
    fi

    #[ -f /lib/modules/r8168_tx.ko ] && rm /lib/modules/r8168.ko

    [ ! -d /lib/firmware ] && mkdir /lib/firmware
    if [ -f /exts/all-modules/firmware.tgz ]; then
      gunzip -c /exts/all-modules/firmware.tgz | tar xvf - -C /lib/firmware/ >/dev/null 2>&1 \
        || echo "Firmware extraction failed" >&2
    fi
    if [ -f /exts/all-modules/firmware-custom.tgz ]; then
      gunzip -c /exts/all-modules/firmware-custom.tgz | tar xvf - -C /lib/firmware/ >/dev/null 2>&1 \
        || echo "Firmware-custom extraction failed" >&2
    fi
    if [ -f /exts/all-modules/firmwareamdgpu.tgz ]; then
      gunzip -c /exts/all-modules/firmwareamdgpu.tgz | tar xvf - -C /lib/firmware/ >/dev/null 2>&1 \
        || echo "Firmwareamdgpu extraction failed" >&2
    fi
    #if [ ${REVISION} = "#64570" ]; then
    #  echo "Modify VERSION file for 7.2.0-64570-1"
    #  sed -i 's#smallfixnumber="0"#smallfixnumber="1"#' /etc.defaults/VERSION
    #  echo 'packing="nano"' >> /etc.defaults/VERSION
    #  echo 'packing_id="1"' >> /etc.defaults/VERSION
    #fi
    [ -f /lib/modules/modules.order ]   || : > /lib/modules/modules.order
    [ -f /lib/modules/modules.builtin ] || : > /lib/modules/modules.builtin
    /usr/sbin/depmod -a
    # Pre-load these with dependency resolution so DSM's later direct insmod
    # (SYNOLoadModules, no deps) finds them already loaded and skips them,
    # avoiding boot-time "Unknown symbol" on their providers.
    /usr/sbin/modprobe cpufreq_ondemand 2>/dev/null
    /usr/sbin/modprobe cpufreq_conservative 2>/dev/null
    /usr/sbin/modprobe i40e 2>/dev/null

    # i915 선제 적재:
    #  - 4.4.302: MSHELL@PeterSuh-Q3 서명 확인 후 Intel GPU 검출 시 적재
    #  - 5.10.55: 서명 확인 없이 Intel GPU 검출 시 적재
    if [ -f /lib/modules/i915.ko ]; then
      I915_OK=0
      case "${LINUX_VER}" in
        4.4.302)
          if grep -qa "MSHELL@PeterSuh-Q3" /lib/modules/i915.ko; then
            I915_OK=1
          else
            echo "all-modules: i915.ko MSHELL signature not found - skip"
          fi
          ;;
        5.10.55)
          I915_OK=1
          ;;
      esac
      if [ "${I915_OK}" = "1" ]; then
        if has_display_pci_vendor "0x8086"; then
          echo "all-modules: Intel GPU detected (${LINUX_VER}) - loading i915"
          /usr/sbin/modprobe i915 && echo "i915 loaded OK" || echo "i915 modprobe failed"
        else
          echo "all-modules: no Intel display-class PCI device found (vendor 8086)"
        fi
      fi
    fi

    # ddsml uses a static modules.alias.4.json and does not recognise amdgpu PCI IDs.
    # eudev auto-loads via dynamic /lib/modules/modules.alias generated by depmod above.
    # When running under ddsml, manually detect AMD VGA (PCI class 0300, vendor 1002)
    # and trigger modprobe so amdgpu loads even without eudev.
    if [ -f /lib/modules/amdgpu.ko ]; then
      if has_display_pci_vendor "0x1002"; then
        echo "all-modules: AMD GPU detected - loading amdgpu (ddsml compatibility)"
        /usr/sbin/modprobe amdgpu && echo "amdgpu loaded OK" || echo "amdgpu modprobe failed"
      else
        echo "all-modules: no AMD display-class PCI device found (vendor 1002)"
      fi
    fi
  else
    # PML's main pack is already expanded into this initrd at build time.
    WIFI_PACK_ACTIVE=0
    if [ -f /addons/wifi-modules.pack ]; then
      WIFI_NAME="$(awk -F= '$1=="filename" {print $2; exit}' /addons/wifi-modules.pack)"
      WIFI_SHA="$(awk -F= '$1=="sha256" {print $2; exit}' /addons/wifi-modules.pack)"
      WIFI_FW_SHA="$(awk -F= '$1=="firmware_sha256" {print $2; exit}' /addons/wifi-modules.pack)"
      WIFI_VARIANT="$(awk -F= '$1=="variant" {print $2; exit}' /addons/wifi-modules.pack)"
      WIFI_VARIANT="${WIFI_VARIANT:-wifi}"
      case "$WIFI_VARIANT" in
        wifi|wifi-intel|wifi-intel-legacy) ;;
        *) echo "<3>[TCRP] Invalid Wi-Fi variant" > /dev/kmsg; exit 1 ;;
      esac
      WIFI_EXPECTED="${TARGET_PLATFORM}-${DSM_VER}-${LINUX_VER}-${WIFI_VARIANT}.tgz"
      if [ "$WIFI_NAME" != "$WIFI_EXPECTED" ] ||
         ! echo "$WIFI_SHA" | grep -Eq '^[0-9a-f]{64}$' ||
         ! echo "$WIFI_FW_SHA" | grep -Eq '^[0-9a-f]{64}$' ||
         [ ! -x /usr/sbin/busybox-static ] || [ ! -s "/addons/$WIFI_NAME" ] || [ ! -s /addons/firmwarewifi.tgz ]; then
        echo "<3>[TCRP] Wi-Fi pack marker or assets invalid" > /dev/kmsg
        exit 1
      fi
      if [ "$(/usr/sbin/busybox-static sha256sum "/addons/$WIFI_NAME" | awk '{print $1}')" != "$WIFI_SHA" ] ||
         [ "$(/usr/sbin/busybox-static sha256sum /addons/firmwarewifi.tgz | awk '{print $1}')" != "$WIFI_FW_SHA" ] ||
         ! tar -tzf "/addons/$WIFI_NAME" >/dev/null 2>&1 || ! tar -tzf /addons/firmwarewifi.tgz >/dev/null 2>&1; then
        echo "<3>[TCRP] Wi-Fi pack verification failed" > /dev/kmsg
        exit 1
      fi
      mkdir -p /lib/modules /lib/firmware || exit 1
      rm -f /lib/modules/iwlwifi.ko /lib/modules/iwlmvm.ko /lib/modules/iwldvm.ko /lib/modules/compat.ko
      tar -xzf "/addons/$WIFI_NAME" -C /lib/modules && tar -xzf /addons/firmwarewifi.tgz -C /lib/firmware || exit 1
      WIFI_PACK_ACTIVE=1
      echo "all-modules:PML Wi-Fi modules and firmware overlaid: $WIFI_NAME ($WIFI_VARIANT)"
    fi
    # Overlay the optional detour pack before dependency generation and late
    # copies this combined tree into DSM's persistent root.
    if [ -f /addons/detourbmi2.pack ]; then
      DETOUR_NAME="$(awk -F= '$1=="filename" {print $2; exit}' /addons/detourbmi2.pack)"
      DETOUR_SHA="$(awk -F= '$1=="sha256" {print $2; exit}' /addons/detourbmi2.pack)"
      DETOUR_EXPECTED="${TARGET_PLATFORM}-${DSM_VER}-${LINUX_VER}-detour.tgz"
      DETOUR_FILE="/addons/${DETOUR_NAME}"
      if [ "${DETOUR_NAME}" != "${DETOUR_EXPECTED}" ] ||
         ! echo "${DETOUR_SHA}" | grep -Eq '^[0-9a-f]{64}$' ||
         [ ! -s "${DETOUR_FILE}" ]; then
        echo "<3>[TCRP] detour pack marker does not match running DSM" > /dev/kmsg
        exit 1
      fi
      DETOUR_HASH_TOOL="/usr/sbin/busybox-static"
      if [ -x "${DETOUR_HASH_TOOL}" ]; then
        echo "all-modules:PML detour hash tool found: ${DETOUR_HASH_TOOL}"
      else
        echo "<3>[TCRP] detour hash tool missing or not executable: ${DETOUR_HASH_TOOL}" > /dev/kmsg
        exit 1
      fi
      DETOUR_ACTUAL="$("${DETOUR_HASH_TOOL}" sha256sum "${DETOUR_FILE}" 2>/dev/null | awk '{print $1}')"
      if [ "${DETOUR_ACTUAL}" != "${DETOUR_SHA}" ] ||
         ! tar -tzf "${DETOUR_FILE}" >/dev/null 2>&1 ||
         ! tar -xzf "${DETOUR_FILE}" -C /lib/modules/; then
        echo "<3>[TCRP] detour pack verification/extraction failed (${DETOUR_NAME})" > /dev/kmsg
        exit 1
      fi
      echo "all-modules:PML detour pack overlaid: ${DETOUR_NAME}"
    fi

    # PML's main archive (and optional BMI2 detour overlay) is already staged
    # in /lib/modules. Still install the separate DRM archive, then refresh
    # dependency metadata for both overlays.
    extract_all_modules_drm_pack
    extract_all_modules_i915_firmware
    if [ -f /addons/detourbmi2.pack ] || [ -n "${DRMPACK}" ] || [ "$WIFI_PACK_ACTIVE" = 1 ]; then
      [ -f /lib/modules/modules.order ] || : > /lib/modules/modules.order
      [ -f /lib/modules/modules.builtin ] || : > /lib/modules/modules.builtin
      /usr/sbin/depmod -a || exit 1
    fi
    # Intel's firmware callback requests the opmode asynchronously.  Explicitly
    # load the selected opmode after depmod so DSM does not rely on that request.
    if [ "$WIFI_PACK_ACTIVE" = 1 ]; then
      WIFI_OPMODE=""
      case "$WIFI_VARIANT" in
        wifi-intel) WIFI_OPMODE=iwlmvm ;;
        wifi-intel-legacy) WIFI_OPMODE=iwldvm ;;
      esac
      if [ -n "$WIFI_OPMODE" ]; then
        if [ ! -s "/lib/modules/${WIFI_OPMODE}.ko" ]; then
          echo "<3>[TCRP] Missing Wi-Fi opmode: $WIFI_OPMODE" > /dev/kmsg
        elif (
          # Some DSM kernels already export the LED class API, but depmod
          # also selects a duplicate led-class. Skip only that provider
          # for this invocation; retain normal modprobe dependency handling.
          WIFI_MODPROBE_CONF=""
          if [ "$WIFI_VARIANT" = wifi-intel ] &&
             grep -q ' T devm_led_classdev_register_ext$' /proc/kallsyms; then
            umask 077
            WIFI_MODPROBE_CONF="/tmp/mshell-led-modprobe.$$"
            ( set -C; : > "$WIFI_MODPROBE_CONF" ) || exit 1
            trap 'rm -f "$WIFI_MODPROBE_CONF"' EXIT
            printf 'install led_class /bin/true\n' > "$WIFI_MODPROBE_CONF" || exit 1
            /usr/sbin/modprobe -C "$WIFI_MODPROBE_CONF" "$WIFI_OPMODE"
          else
            /usr/sbin/modprobe "$WIFI_OPMODE"
          fi
        ); then
          echo "all-modules:PML Wi-Fi opmode loaded: $WIFI_OPMODE"
        else
          echo "<3>[TCRP] Wi-Fi opmode modprobe failed: $WIFI_OPMODE" > /dev/kmsg
        fi
      fi
    fi
  fi

elif [ "${1}" = "late" ]; then
  echo "all-modules - ${1}"

  #for file in /exts/all-modules/modules-${TARGET_PLATFORM}*${LINUX_VER}.tgz; do
  #  if [ -f "$file" ]; then
  #    gunzip -c "$file" | tar xvf - -C /tmpRoot/lib/modules/ >/dev/null 2>&1
  #    break
  #  fi
  #done
  
  [ -f "/addons/pml_on" ] && echo "/addons/pml_on file exists PML MOTHOD" || echo "/addons/pml_on file not exists IML MOTHOD"

  MODULES_DIR="/tmpRoot/usr/lib/modules"
  MODULES_BAK="${MODULES_DIR}.bak"
  META_FILE="${MODULES_DIR}.bak.meta"          # BAK 지문 (BAK 외부 보관)
  PML_MARKER="${MODULES_DIR}.pml_active"       # PML 오염 흔적 마커 (지문 기록)
  SRC_MODULES="/usr/lib/modules"

  # /bin/cp 사용 (initrd 네이티브, 의존성 없음)
  CP="/bin/cp"
  RM="/bin/rm"

  CURRENT_FP="$(get_dsm_fingerprint /tmpRoot)"
  SAVED_FP="$(cat "${META_FILE}" 2>/dev/null || true)"
  MARKER_FP="$(cat "${PML_MARKER}" 2>/dev/null || true)"

  if [ -f "/addons/pml_on" ]; then
    echo "handle modules to /tmpRoot..."

    if [ -d "${MODULES_BAK}" ] && [ -n "$(ls ${MODULES_BAK}/ 2>/dev/null)" ] \
       && [ "${SAVED_FP}" = "${CURRENT_FP}" ]; then
        echo "restore from backup modules (fingerprint OK: ${CURRENT_FP})"
        ${RM} -rf "${MODULES_DIR}"
        ${CP} -rpf "${MODULES_BAK}" "${MODULES_DIR}" \
            || { echo "ERROR: restore failed!"; exit 1; }
    else
        if [ -d "${MODULES_BAK}" ] && [ "${SAVED_FP}" != "${CURRENT_FP}" ]; then
            echo "<4>[TCRP] BAK fingerprint mismatch (saved='${SAVED_FP}' current='${CURRENT_FP}') - recapture" > /dev/kmsg
        else
            echo "backup modules (first capture): ${CURRENT_FP}"
        fi
        ${RM} -rf "${MODULES_BAK}"
        ${CP} -rpf "${MODULES_DIR}" "${MODULES_BAK}" \
            || { echo "ERROR: backup failed!"; exit 1; }
        echo "${CURRENT_FP}" > "${META_FILE}"
    fi

    if [ -f /addons/wifi-modules.pack ]; then
      rm -f "${MODULES_DIR}/iwlwifi.ko" "${MODULES_DIR}/iwlmvm.ko" \
        "${MODULES_DIR}/iwldvm.ko" "${MODULES_DIR}/compat.ko"
    fi
    ${CP} -rpf "${SRC_MODULES}/"* "${MODULES_DIR}" \
        || { echo "ERROR: module copy failed!"; exit 1; }

    # PML 오염 흔적 마커 — IML 부팅 시 이 파일이 있으면 복원 트리거
    echo "${CURRENT_FP}" > "${PML_MARKER}"
    echo "PML pollution marker written: ${CURRENT_FP}"

    echo "modules copy done."
    [ -f /tmpRoot/lib/modules/modules.order ]   || : > /tmpRoot/lib/modules/modules.order
    [ -f /tmpRoot/lib/modules/modules.builtin ] || : > /tmpRoot/lib/modules/modules.builtin
    echo "Rebuilding module dependencies in /tmpRoot..."
    if run_pml_target_depmod /tmpRoot; then
        echo "[TCRP] DEPMOD status=success event=late mode=PML target=/tmpRoot method=${DEPMOD_METHOD}"
    else
        DEPMOD_EXIT=$?
        echo "[TCRP] DEPMOD status=failed exit=${DEPMOD_EXIT} event=late mode=PML target=/tmpRoot method=${DEPMOD_METHOD}" >&2
        echo "<3>[TCRP] WARNING: chroot depmod failed exit=${DEPMOD_EXIT}" > /dev/kmsg
    fi

  else
    if [ -e "/addons/hda1-smallfix" ]; then
      # Bundle가 일부만 배포되었거나 손상된 경우도 BAK로 우회하지 않는다.
      restore_modules_from_hda1 || true
    else
      iml_restore_log "INFO source=BAK reason=U0 bundle absent"
      # IML 모드: PML 오염이 "확실한" 경우만 복원
      # 조건 3중:
    #   1) PML 마커 존재 (= 직전 부팅 중 한 번이라도 PML 오버레이 있었음)
    #   2) 마커 지문 == 현재 지문 (= 같은 플랫폼/DSM에서 발생한 오염)
    #   3) BAK 지문 == 현재 지문 (= BAK가 현재 DSM에 유효)
    # 셋 다 만족할 때만 복원, 아니면 rootfs 불변
    if [ -f "${PML_MARKER}" ] \
       && [ "${MARKER_FP}" = "${CURRENT_FP}" ] \
       && [ -d "${MODULES_BAK}" ] && [ -n "$(ls ${MODULES_BAK}/ 2>/dev/null)" ] \
       && [ "${SAVED_FP}" = "${CURRENT_FP}" ]; then
        echo "IML mode: PML pollution confirmed (marker=${MARKER_FP}) - restoring"
        # 이전 오염본 1개 롤링 보존
        ${RM} -rf "${MODULES_DIR}.polluted.prev" 2>/dev/null
        /bin/mv "${MODULES_DIR}" "${MODULES_DIR}.polluted.prev" 2>/dev/null
        ${CP} -rpf "${MODULES_BAK}" "${MODULES_DIR}" \
            || { echo "ERROR: IML restore failed!"; exit 1; }
        # 마커 제거 — 일회성 복원 (다음 IML 부팅에서 재실행 방지)
        ${RM} -f "${PML_MARKER}"
        echo "IML restore done, PML marker cleared."
        [ -f /tmpRoot/lib/modules/modules.order ]   || : > /tmpRoot/lib/modules/modules.order
        [ -f /tmpRoot/lib/modules/modules.builtin ] || : > /tmpRoot/lib/modules/modules.builtin
        if chroot /tmpRoot /sbin/depmod -a 2>/dev/null; then
            iml_restore_log "SUCCESS source=BAK target=/tmpRoot/lib/modules dsm=${CURRENT_FP} depmod=complete"
        else
            iml_restore_log "ERROR source=BAK stage=depmod failed after restore"
        fi
    elif [ -f "${PML_MARKER}" ] && [ "${MARKER_FP}" != "${CURRENT_FP}" ]; then
        echo "<4>[TCRP] IML mode: PML marker fingerprint mismatch (marker='${MARKER_FP}' current='${CURRENT_FP}') - leave rootfs intact" > /dev/kmsg
    elif [ -f "${PML_MARKER}" ] && [ "${SAVED_FP}" != "${CURRENT_FP}" ]; then
        echo "<4>[TCRP] IML mode: BAK fingerprint mismatch (saved='${SAVED_FP}' current='${CURRENT_FP}') - leave rootfs intact" > /dev/kmsg
    else
        echo "IML mode: no PML pollution evidence - nothing to restore"
      fi
    fi
  fi

  if [ "$TARGET_PLATFORM" = "broadwell" ]||[ "$TARGET_PLATFORM" = "broadwellnk" ]; then
    [ -f /lib/modules/dca.ko ] && modprobe dca && echo "dca loaded"
  fi

  #if lsmod | grep -q "^r8168_tx"; then
  #  rm /tmpRoot/lib/modules/r8168.ko && echo "tmpRoot r8168.ko removed" || echo "Failed to remove tmpRoot r8168.ko"
  #fi

  [ ! -d /tmpRoot/lib/firmware ] && mkdir /tmpRoot/lib/firmware
  if [ -f /addons/wifi-modules.pack ] && [ -f /addons/firmwarewifi.tgz ]; then
    WIFI_FW_SHA="$(awk -F= '$1=="firmware_sha256" {print $2; exit}' /addons/wifi-modules.pack)"
    if [ ! -x /usr/sbin/busybox-static ] || ! echo "$WIFI_FW_SHA" | grep -Eq '^[0-9a-f]{64}$' ||
       [ "$(/usr/sbin/busybox-static sha256sum /addons/firmwarewifi.tgz | awk '{print $1}')" != "$WIFI_FW_SHA" ]; then
      echo "ERROR: Wi-Fi firmware verification failed" >&2
      exit 1
    fi
    tar -xzf /addons/firmwarewifi.tgz -C /tmpRoot/lib/firmware || exit 1
  fi
  if [ -f /exts/all-modules/firmware.tgz ]; then
    gunzip -c /exts/all-modules/firmware.tgz | tar xvf - -C /tmpRoot/lib/firmware/ >/dev/null 2>&1 \
      || echo "Firmware extraction failed" >&2
  fi
  if [ -f /exts/all-modules/firmware-custom.tgz ]; then
    gunzip -c /exts/all-modules/firmware-custom.tgz | tar xvf - -C /tmpRoot/lib/firmware/ >/dev/null 2>&1 \
      || echo "Firmware-custom extraction failed" >&2
  fi
  if [ -f /exts/all-modules/firmwarei915.tgz ]; then
    gunzip -c /exts/all-modules/firmwarei915.tgz | tar xvf - -C /tmpRoot/lib/firmware/ >/dev/null 2>&1 \
      || echo "Firmwarei915 extraction failed" >&2
  fi
  if [ -f /exts/all-modules/firmwareamdgpu.tgz ]; then
    gunzip -c /exts/all-modules/firmwareamdgpu.tgz | tar xvf - -C /tmpRoot/lib/firmware/ >/dev/null 2>&1 \
      || echo "Firmwareamdgpu extraction failed" >&2
  fi    # patch smallfixversion for 7.2.0-64570-1

  #if [ ${REVISION} = "#64570" ]; then
  #  echo "Copy the modified version files for 7.2.0-64570-1 to /tmpRoot"
  #  cp -vf /etc.defaults/VERSION /tmpRoot/etc.defaults/VERSION
  #  cp -vf /etc.defaults/VERSION /tmpRoot/etc/VERSION
  #fi

fi

#if [ "$TARGET_PLATFORM" = "apollolake" ]||[ "$TARGET_PLATFORM" = "geminilake" ]; then
#  tar xvfz /exts/all-modules/${TARGET_PLATFORM}*${LINUX_VER}.tgz -C /exts/all-modules/ modules.*
#  cp -vf /exts/all-modules/modules.* /lib/modules
#fi
