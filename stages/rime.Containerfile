# stage 4/5: Rime data + language model.
#
# The input method itself (fcitx5, fcitx5-rime, librime-octagram) is installed
# by the desktop stage along with the rest of the desktop. This stage only lays
# down data under /usr/share/rime-data, which is librime's shared_data_dir:
# librime resolves config resources in the user directory first and falls back
# to shared (src/rime/service.cc, CreateResourceResolver ->
# FallbackResourceResolver(user_data_dir, shared_data_dir)). Schemas,
# dictionaries, the *.custom.yaml patches and the language model therefore work
# without anything being copied into $HOME, and a user's own
# ~/.local/share/fcitx5/rime/rime_frost.custom.yaml still wins over these.
#
# Why a stage of its own instead of folding it into desktop: the content is the
# same for all 15 machines, so it becomes one layer the registry stores once,
# not once per desktop.
#
# Sources, deliberately rolling - upstream releases are followed on every build:
#   白霜拼音   rime-frost latest          rime-frost-schemas.zip   43 MB -> 110 MB
#   万象模型   rime-wanxiang-data LTS      wanxiang-lts-zh-hans.gram  382 MB
#
# The 万象 URL must name the LTS tag explicitly: latest points at dict-nightly,
# which does not carry this .gram (404), so latest/download cannot be used here.
#
# Nothing is pinned to a hash on purpose. The RUN prints both sha256 sums into
# the build log, so any image can still be traced back to the exact bytes it was
# built from, without freezing the content.
#
# How librime picks a *.custom.yaml up: every schema gets <schema_id>.custom
# auto-patched in (src/rime/config/auto_patch_config_plugin.cc), so one small
# patch per schema id is enough - no schema file is edited.
#
# unzip is removed with rpm -e, not dnf5 remove. Inside a container dnf5 treats
# every package as auto-installed, so `remove` also takes away anything nothing
# else depends on - the build log shows ark, ark-libs and zip going down together
# with unzip, and `--no-autoremove` does not stop it. rpm -e touches exactly the
# package named and leaves the manifest's own packages alone.

ARG BASE
FROM ${BASE}

ARG RIME_DIR=/usr/share/rime-data
ARG RIME_FROST_URL=https://github.com/gaboolic/rime-frost/releases/latest/download/rime-frost-schemas.zip
ARG WANXIANG_URL=https://github.com/amzxyz/rime-wanxiang-data/releases/download/LTS/wanxiang-lts-zh-hans.gram

RUN set -eux; \
    dnf5 -y install curl unzip; \
    dnf5 -y clean all; \
    mkdir -p "$RIME_DIR"; \
    curl -fL --retry 5 --retry-delay 5 --max-time 600 \
      -o /tmp/rime-schemas.zip "$RIME_FROST_URL"; \
    sha256sum /tmp/rime-schemas.zip; \
    unzip -q -o /tmp/rime-schemas.zip -d "$RIME_DIR"; \
    rm -f /tmp/rime-schemas.zip; \
    curl -fL --retry 5 --retry-delay 5 --max-time 1800 \
      -o "$RIME_DIR/wanxiang-lts-zh-hans.gram" "$WANXIANG_URL"; \
    sha256sum "$RIME_DIR/wanxiang-lts-zh-hans.gram"; \
    if rpm -q unzip >/dev/null 2>&1; then \
        rpm -e --nodeps unzip; \
    fi; \
    dnf5 -y clean all; \
    rm -f /var/log/dnf5.log* /var/log/dnf.log* /var/log/hawkey.log* \
      /var/log/akmods/akmods.log*; \
    rm -rf /tmp/* /var/tmp/* /var/cache/* /var/lib/dnf

# ---- 万象语言模型 patch ----------------------------------------------------
# 白霜拼音 README「语言模型」一节给的参数，只把 language 从 zh-moqi（墨奇小
# 模型）换成万象 LTS；non_collocation_penalty 保持 -4，那是按白霜词库调的，
# 万象自己的 -6/-14/-18 是按万象词库调的，两套词库结构不同，混用会互相打架。
#
# 写进全拼和四种双拼（自然码 / 小鹤 / 微软 / 搜狗）；其余方案（九键、笔画、
# 五笔、注音等）不接模型，它们本来也不是整句输入。
#
# 想自己调参数：把对应的 *.custom.yaml 复制到
# ~/.local/share/fcitx5/rime/ 再改，用户目录里的同名文件优先级更高。
RUN set -eux; \
    for id in rime_frost rime_frost_double_pinyin \
              rime_frost_double_pinyin_flypy rime_frost_double_pinyin_mspy \
              rime_frost_double_pinyin_sogou; do \
      printf '%s\n' \
        'patch:' \
        '  grammar:' \
        '    language: wanxiang-lts-zh-hans' \
        '    collocation_max_length: 5' \
        '    collocation_min_length: 2' \
        '    collocation_penalty: -14' \
        '    non_collocation_penalty: -4' \
        '    weak_collocation_penalty: -100' \
        '  translator/contextual_suggestions: true' \
        '  translator/max_homophones: 4' \
        '  translator/max_homographs: 2' \
        > "$RIME_DIR/$id.custom.yaml"; \
    done

# No `bootc container lint` in this stage. This file is stage 4/5 and the
# overlay stage comes after it, so a lint here would judge an image that is not
# final yet. The check runs in build.sh step 6, on the composed image after
# every stage has written - the place bootc-compatible-images(7) is talking
# about.
