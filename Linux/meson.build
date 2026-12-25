# The Linux environment for the app: the fork's kernel (subprojects/ish, a link that build.sh makes) and ./bridge, in one
# library that shows the functions of include/indium_linux.h. The kernel is a library to whoever embeds it, as for its own
# command line and iSH's app; the bridge gives it what is the app's (fs_register, char_devs, sock_policy_hook).
project('indium-linux', 'c',
    default_options: ['c_std=gnu11', 'warning_level=2', 'buildtype=release', 'b_ndebug=false', 'default_library=static'])
cc = meson.get_compiler('c')
system = host_machine.system()

ish = subproject('ish', default_options: ['guest_arch=arm64']).get_variable('ish')
bridge = files(
    'bridge/ilx_bridge.c',
    'bridge/ilx_image.c',
    'bridge/ilx_video.c',
)
args = ['-Wno-switch', '-Wno-unused-parameter']

if system == 'darwin'
    # One archive, with the kernel's in it.
    static_library('indium_linux', bridge, dependencies: ish.as_link_whole(), c_args: args)
else
    # Nothing but its own functions is seen: the app may have a SQLite and a zlib, too.
    link_args = system == 'windows' ? ['-s'] : ['-s', '-Wl,--version-script=' + meson.current_source_dir() / 'exports.map',
        '-Wl,-z,defs', '-Wl,-Bsymbolic', '-Wl,--gc-sections']
    if system == 'android'
        link_args += '-Wl,-z,max-page-size=16384'
    endif
    shared_library('indium_linux', bridge,
        name_prefix: system == 'windows' ? '' : 'lib',
        dependencies: [ish, cc.find_library('z')],
        c_args: args + '-DINDIUM_LINUX_BUILD',
        link_args: link_args,
        link_depends: 'exports.map')
endif
