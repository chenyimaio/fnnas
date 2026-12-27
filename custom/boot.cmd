setenv bootargs "root=/dev/mmcblk0p2 rootwait rootfstype=btrfs console=tty1 console=ttyS0,1500000 loglevel=8 rw cgroup_enable=cpuset cgroup_memory=1 cgroup_enable=memory"
load mmc 1:1 0x00280000 /vmlinuz-6.18.65-x88pro13
load mmc 1:1 0x08300000 /dtb/rockchip/rk3528-x88pro13.dtb
booti 0x00280000 - 0x08300000
