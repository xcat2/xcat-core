#!/bin/bash
# Postscripts ship separately from xCAT-genesis-scripts/usr/lib/xcat/fips.sh but must use the same FIPS policy.
# BEGIN generated FIPS policy: build-utils/sync-fips-policy --write
xcat_fips_enabled()
{
    grep -q '^1$' "${1:-/proc/sys/crypto/fips_enabled}" 2>/dev/null
}

xcat_fips_state()
{
    if xcat_fips_enabled "${1:-}"; then
        printf '1'
    else
        printf '0'
    fi
}

xcat_generate_discovery_private_key()
{
    case "$1" in
        1) openssl ecparam -name prime256v1 -genkey -noout -out "$2" ;;
        0) openssl genrsa -out "$2" 1024 ;;
        *) return 1 ;;
    esac
}

xcat_discovery_public_key()
{
    case "$1" in
        0|1) ;;
        *) return 1 ;;
    esac
    openssl pkey -in "$2" -pubout 2>/dev/null ||
        openssl rsa -in "$2" -pubout 2>/dev/null ||
        openssl ec -in "$2" -pubout
}
# END generated FIPS policy

xcat_prepare_discovery_key()
{
    case "$1" in
        1) xcat_generate_discovery_private_key "$1" "$2" ;;
        0) [ -s "$2" ] || xcat_generate_discovery_private_key "$1" "$2" ;;
        *) return 1 ;;
    esac
}

function hashencode(){
    local str_map="$1"
    echo `echo $str_map | sed 's/\./xDOTx/g' | sed 's/:/xCOLONx/g' | sed 's/,/:xCOMMAx/g' | sed 's/-/xHYPHENx/g'`
}

function hashset(){
    local str_hashname="hash${1}${2}"
    local str_value=$3
    str_hashname=$(hashencode $str_hashname)
    eval "${str_hashname}='${str_value}'"
}

function hashget(){
    local str_hashname="hash${1}${2}"
    str_hashname=$(hashencode $str_hashname)
    eval echo "\$${str_hashname}"
}

# True when the live MTU of NIC $1 differs from the MTU $2 the networks table declares.
# A wanted value that is empty or not a number means the network declares no MTU.
xcat_nic_mtu_changed()
{
    local nic="$1"
    local wanted="$2"
    local live

    [ -n "$nic" ] || return 1
    case "$wanted" in
        ''|*[!0-9]*) return 1 ;;
    esac

    live=$(ip link show dev "$nic" 2>/dev/null | sed -n 's/.*[[:space:]]mtu[[:space:]]\{1,\}\([0-9]\{1,\}\).*/\1/p' | head -1)
    [ -n "$live" ] || return 1
    [ "$live" != "$wanted" ]
}

# Match the OSVER forms currently used by EL9+ postscript paths.
xcat_is_el9_or_later()
{
    [[ "$1" =~ ^(rhel|rhels|alma|almalinux|rocky|centos|ol)(9|1[0-9]) ]]
}

xcat_is_openeuler()
{
    case "$1" in
        openeuler*) return 0 ;;
        ?*) return 1 ;;
    esac
    grep -Eq '^ID="?openEuler"?$' /etc/os-release 2>/dev/null
}

# xcat_nm_conn_file <connection> -- the file NetworkManager reports, or non-zero if none.
# NM renames it when a file of the plain name exists, so resolve rather than compose.
xcat_nm_conn_file()
{
    local uuid
    local file
    uuid=$(nmcli -g connection.uuid connection show "$1" 2>/dev/null)
    [ -n "$uuid" ] || return 1
    file=$(nmcli -t -f UUID,FILENAME connection show 2>/dev/null | sed -n "s|^${uuid}:||p" | head -1)
    [ -n "$file" ] || return 1
    echo "$file"
}

# xcat_persist_nic_extra_param <file> <name> <value> -- a keyfile takes the key under [user]
# with an "xcat." prefix, an ifcfg file takes it plain. An existing line of that key is replaced.
xcat_persist_nic_extra_param()
{
    local file="$1"
    local name="$2"
    local value="$3"
    local key="$name"
    local section=""
    local tmp
    if [ -z "$file" ] || [ ! -f "$file" ]; then
        echo "xcat_persist_nic_extra_param: no profile file '$file'" >&2
        return 1
    fi
    if [ -z "$name" ]; then
        echo "xcat_persist_nic_extra_param: no key name for '$file'" >&2
        return 1
    fi
    case "$file" in
        *.nmconnection)
            key="xcat.${name}"
            section="user"
            ;;
    esac
    tmp=$(mktemp) || return 1
    # awk ends every line it prints with a newline, so a profile without a final newline
    # does not join the new key to its last line.
    XCAT_KEY="$key" XCAT_VALUE="$value" XCAT_SECTION="$section" awk '
        BEGIN {
            key = ENVIRON["XCAT_KEY"]; line = key "=" ENVIRON["XCAT_VALUE"]
            sect = ENVIRON["XCAT_SECTION"]; insect = (sect == ""); seen = 0; done = 0
        }
        /^\[.*\]$/ {
            if (insect && !done) { print line; done = 1 }
            insect = ($0 == "[" sect "]"); if (insect) seen = 1
            print; next
        }
        insect && index($0, key "=") == 1 {
            if (!done) { print line; done = 1 }
            next
        }
        { print }
        END {
            if (!done) {
                if (sect != "" && !seen) print "[" sect "]"
                print line
            }
        }
    ' "$file" >"$tmp" && cat "$tmp" >"$file"
    local rc=$?
    rm -f "$tmp"
    [ "$rc" -eq 0 ] || return "$rc"
    [ -z "$section" ] || chmod 600 "$file"
}

# xcat_nm_persist_nic_extra_params <connection> <params>... -- write each nicextraparams
# entry ("KEY=value KEY2=value", or "default") into the file NM reports for <connection>.
# nmcli con up drops keys NM does not model, so call this after the last one, with no reload.
xcat_nm_persist_nic_extra_params()
{
    local conn="$1"
    local file
    local ep
    local j
    local wanted=""
    shift
    for ep in "$@"; do
        [ -n "$ep" ] && [ "$ep" != "default" ] && wanted=1
    done
    [ -n "$wanted" ] || return 0
    if ! file=$(xcat_nm_conn_file "$conn") || [ ! -f "$file" ]; then
        echo "xcat_nm_persist_nic_extra_params: NetworkManager reports no file for '$conn'" >&2
        return 1
    fi
    for ep in "$@"; do
        [ -z "$ep" ] && continue
        [ "$ep" = "default" ] && continue
        parse_nic_extra_params "$ep"
        j=0
        while [ $j -lt ${#array_extra_param_names[@]} ]; do
            xcat_persist_nic_extra_param "$file" \
                "${array_extra_param_names[$j]}" "${array_extra_param_values[$j]}" || return 1
            j=$((j+1))
        done
    done
}

xcat_uses_nm_keyfile()
{
    xcat_is_el9_or_later "$1" && return 0
    [ "$networkmanager_active" = "1" ] && xcat_is_openeuler "$1" || return 1
    local file
    file=$(xcat_nm_conn_file "$2") || return 1
    case "$file" in
        /etc/NetworkManager/system-connections/*|/run/NetworkManager/system-connections/*|/var/run/NetworkManager/system-connections/*)
            return 0 ;;
        *) return 1 ;;
    esac
}

function debianpreconf(){
    #create the config sub dir
    if [ ! -d "/etc/network/interfaces.d" ];then
        mkdir -p "/etc/network/interfaces.d"
    fi
    #search xcat flag
    grep '#XCAT_CONFIG' /etc/network/interfaces
    if [ $? -eq 0 ];then
        return
    fi

    #back up the old interface configure
    if [ ! -e "/etc/network/interfaces.bak" ];then
        mv /etc/network/interfaces /etc/network/interfaces.bak
    fi

    #create the new config file
    echo "#XCAT_CONFIG" > /etc/network/interfaces
    echo "source /etc/network/interfaces.d/*" >> /etc/network/interfaces

    local str_conf_file=''

    #read the backfile
    cat /etc/network/interfaces.bak | while read str_line
    do
        if [ ! "$str_line" ];then
            continue
        fi
        local str_first_char=${str_line:0:1}
        if [ $str_first_char = '#' ];then
            continue
        fi

        local str_conf_type=`echo $str_line | cut -d" " -f1`
        if [ $str_conf_type = 'auto' -o $str_conf_type = 'allow-hotplug' ];then
            str_line=${str_line#$str_conf_type}
            for str_nic_name in $str_line; do
                echo "$str_conf_type $str_nic_name" > "/etc/network/interfaces.d/$str_nic_name"
            done
        elif [ $str_conf_type = 'iface' -o $str_conf_type = 'mapping' ];then
            #find out the nic name, should think about the eth0:1
            str_nic_name=`echo $str_line | cut -d" " -f 2 | cut -d":" -f 1`
            str_conf_file="/etc/network/interfaces.d/$str_nic_name"
            if [ ! -e $str_conf_file ];then
                echo "auto $str_nic_name" > $str_conf_file
            fi

            #write lines into the conffile
            echo $str_line >> $str_conf_file
        else
            # Write the remaining lines of the nic conf info to conffile
            # It is possible that there are some lines at the beginning of /etc/network/interfaces,
            # that we could not recognize, ignore these lines. The indication is that the str_conf_file is empty
            if [ ! -z "$str_conf_file" ]; then
                echo $str_line >> $str_conf_file
            fi
        fi
    done
}

#tranfer the netmask to prefix for ipv4
function v4mask2prefix(){
    local num_bits=0
    local old_ifs=$IFS
    IFS=$'.'
    local array_num_temp=($1)
    IFS=$old_ifs
    for num_dec in ${array_num_temp[@]}
    do
        case $num_dec in
            255) let num_bits+=8;;
            254) let num_bits+=7;;
            252) let num_bits+=6;;
            248) let num_bits+=5;;
            240) let num_bits+=4;;
            224) let num_bits+=3;;
            192) let num_bits+=2;;
            128) let num_bits+=1;;
            0) ;;
            *) echo "Error: $dec is not recognised"; exit 1
        esac
    done
    echo "$num_bits"
}

function v4prefix2mask(){
    local a=$1
    local b=0
    local num_index=1
    local str_temp=''
    local str_mask=''
    [ ! $a ] && a=0
    while [[ $num_index -le 4 ]]
    do
        if [ $a -ge 8 ];then
            b=8
            a=$((a-8))
        else
            b=$a
            a=0
        fi
        case $b in
            0) str_temp="0";;
            1) str_temp="128";;
            2) str_temp="192";;
            3) str_temp="224";;
            4) str_temp="240";;
            5) str_temp="248";;
            6) str_temp="252";;
            7) str_temp="254";;
            8) str_temp="255";;
        esac

        str_mask=$str_mask$str_temp"."

        num_index=$((num_index+1))
    done

    str_mask=`echo $str_mask | sed 's/\.$//'`
    echo "$str_mask"
}

function v4calcbcase(){
    local str_mask=$2
    echo $str_mask | grep '\.' > /dev/null
    if [ $? -ne 0 ];then
        str_mask=$(v4prefix2mask $str_mask)
    fi
    local str_bcast=''
    local str_temp=''
    local str_ifs=$IFS
    IFS=$'.'
    local array_ip=($1)
    local array_mask=($str_mask)
    IFS=$str_ifs

    if [ ${#array_ip[*]} -ne 4 -o ${#array_mask[*]} -ne 4 ];then
        echo "255.255.255.255"
        return
    fi

    for index in {0..3}
    do
        str_temp=`echo $[ ${array_ip[$index]}|(${array_mask[$index]} ^ 255) ]`
        str_bcast=$str_bcast$str_temp"."
    done

    str_bcast=`echo $str_bcast | sed 's/\.$//'`
    echo "$str_bcast"
}

function v4calcnet(){
    local str_mask=$2
    echo $str_mask | grep '\.' > /dev/null
    if [ $? -ne 0 ];then
        str_mask=$(v4prefix2mask $str_mask)
    fi
    local str_net=''
    local str_temp=''
    local str_ifs=$IFS
    IFS=$'.'
    local array_ip=($1)
    local array_mask=($str_mask)
    IFS=$str_ifs

    for index in {0..3}
    do
        str_temp=`echo $[ ${array_ip[$index]}&${array_mask[$index]} ]`
        str_net=$str_net$str_temp"."
    done

    str_net=`echo $str_net | sed 's/\.$//'`
    echo "$str_net"
}

function v6expand(){
    local str_v6address=$1
    str_v6address=${str_v6address%%/*}
    echo "$str_v6address" | grep '::' > /dev/null
    if [ $? -ne 0 ];then
        echo "$str_v6address"
        return
    fi

    local num_colon=`echo "$str_v6address" | grep -o ':' | wc -l`
    local num_omit=$((7-num_colon))
    local str_temp=0
    local num_index=1
    while [ $num_index -le $num_omit  ];do
        str_temp=$str_temp":0"
        num_index=$((num_index+1))
    done

    str_v6address=`echo $str_v6address | sed "s/::/:$str_temp:/" | sed 's/^:/0:/' | sed 's/:$/:0/'`
    echo "$str_v6address"
}

function v6prefix2mask(){
    local num_v6prefix=$1
    num_v6prefix=`echo $num_v6prefix | sed 's:/::g'`
    if [ $num_v6prefix -gt 128 ];then
        $num_v6prefix=128
    fi

    if [ $num_v6prefix -le 0 ];then
        $num_v6prefix=1
    fi

    local num_i=1
    local str_mask=''
    while [ $num_i -le 8 ];do
        if [ $num_v6prefix -ge 16 ];then
            str_mask=$str_mask"ffff:"
            num_v6prefix=$((num_v6prefix-16))
        elif [ $num_v6prefix -eq 0 ];then
            str_mask=$str_mask"0:"
        else
            local str_temp=$(((65535>>$num_v6prefix)^65535))
            str_temp=`echo "$str_temp"|awk '{printf("%x\n",$0)}'`
            str_mask=$str_mask"$str_temp:"
            num_v6prefix=0
        fi
        num_i=$((num_i+1))
    done

    str_mask=`echo $str_mask | sed 's/:$//'`
    echo "$str_mask"
}

function v6calcnet(){
    local str_v6ip=$(v6expand $1)
    local str_v6mask=$2
    local str_v6net=''

    echo "$str_v6maks " | grep ':' > /dev/null
    if [ $? -ne 0 ];then
        str_v6mask=$(v6prefix2mask $str_v6mask)
    fi

    local str_old_ifs=$IFS
    IFS=$':'
    local array_ip=($str_v6ip)
    local array_mask=($str_v6mask)
    IFS=$str_old_ifs

    for num_i in {0..7}
    do
        str_temp=$(( 0x${array_ip[$num_i]} & 0x${array_mask[$num_i]} ))
        str_temp=`echo $str_temp | awk '{printf("%x\n",$0)}'`
        str_v6net=$str_v6net$str_temp":"
    done

    str_v6net=`echo $str_v6net | sed 's/:$//'`
    echo "$str_v6net"
}


function servicemap {
   local svcname=$1
   local svcmgrtype=$2
   local svclistname=

   # if there are more than 1 possible service names for a service among
   # different os distributions and os releases, the service should be
   # specified with structure
   # INIT_(general service name) = "list of possible service names"
   #
   INIT_dhcp="dhcp3-server dhcpd isc-dhcp-server kea-dhcp4";

   INIT_nfs="nfsserver nfs-server nfs nfs-kernel-server";

   INIT_named="named bind9";

   INIT_syslog="syslog syslogd rsyslog";

   INIT_firewall="iptables firewalld ufw";

   INIT_http="apache2 httpd";

   INIT_ntpserver="ntpd ntp";

   INIT_mysql="mysqld mysql";

   INIT_ssh="sshd ssh";

   local path=
   local postfix=""
   local svcmgrcmd=
   local retdefault=$svcname
   local svcvar=${svcname//[-.]/_}
   if [ "$svcmgrtype" = "0"  ];then
      #for sysvinit
      path="/etc/init.d/"
      svcmgrcmd="service"
   elif [ "$svcmgrtype" = "1"  ];then
      #for systemd
      #retdefault=$svcname.service
      #ubuntu 16.04 replace upstart with systemd,
      #all the service unit files are placed under /lib/systemd/system/ on ubuntu
      #all the service unit files are placed under /usr/lib/systemd/system/ on redhat and sles
      #path should be delimited with space
      path="/usr/lib/systemd/system/ /lib/systemd/system/ /etc/systemd/system/"
      postfix=".service"
      svcmgrcmd="systemctl"
   elif [ "$svcmgrtype" = "2"  ];then
      #for upstart
      path="/etc/init/"
      postfix=".conf"
      svcmgrcmd="initctl"
   fi

   #check whether the service management command exists
   type $svcmgrcmd >/dev/null 2>&1
   if [ $? -ne 0 ];then
       echo ""
       return
   fi

   svclistname=INIT_$svcvar
   local svclist=$(eval echo \$$svclistname)

   if [ -z "$svclist" ];then
      svclist="$retdefault"
   fi

   for name in `echo $svclist`
   do
       for ipath in `echo $path`;do
           if [ -e "$ipath$name$postfix"  ];then
              echo "$name"
              return
           fi
       done
   done

   echo ""
}

#some special services cannot be processed in sysVinit, upstart and systemd framework, should be process here...
#Notice:
# return value:
# 127 :         if the service $svcname cannot be processed in this function
# otherwise:    the return value of the service action

function specialservicemgr {
   local svcname=$1
   local action=$2

   if [ "$svcname" = "firewall"  ];then
      type -P SuSEfirewall2 >/dev/null 2>&1
      if [ "$?" = "0" ] ;then
         case "$action" in
              "start"|"stop")
              SuSEfirewall2 $action
              ;;
              "restart")
              SuSEfirewall2 stop
              SuSEfirewall2 start
              ;;
              "disable")
              SuSEfirewall2 off
              ;;
              "enable")
              SuSEfirewall2 on
              ;;
              "status")
              service SuSEfirewall2_setup status
              ;;
              *)
              return 127
              ;;
         esac
         return $?
      fi
   fi

   return 127
}

function startservice {
   local svcname=$1

   local retval
   specialservicemgr "$svcname" start
   retval=$?
   if [ "$retval" != "127"  ]; then
      return $retval
   fi


   local cmd=
   local svcunit=`servicemap $svcname 1`
   local svcjob=`servicemap $svcname 2`
   local svcd=`servicemap $svcname 0`

   if [ -n "$svcunit"  ];then
      cmd="systemctl start $svcunit"
   elif [ -n "$svcjob"  ];then
      cmd="initctl start $svcjob";
   elif [ -n "$svcd"  ];then
      cmd="service $svcd start";
   fi

   if [ -z "$cmd"  ];then
      return 127
   fi

   #for the linux distributions with systemd support
   #In the chrooted env, the system management commands(start/stop/restart) will be ignored and the return code is 0
   #need to return the proper code in the chrooted scenario
   local retmsg
   retmsg=`$cmd 2>&1`
   retval=$?
   [ "$retval" = "0" ] && (echo "$retmsg" | grep -i "Running in chroot,\s*ignoring .*" >/dev/null 2>&1)   && retval=1

   return $retval
}



function stopservice {
   local svcname=$1

   local retval
   specialservicemgr "$svcname" stop
   retval=$?
   if [ "$retval" != "127"  ]; then
      return $retval
   fi

   local cmd=
   local svcunit=`servicemap $svcname 1`
   local svcjob=`servicemap $svcname 2`
   local svcd=`servicemap $svcname 0`

   if [ -n "$svcunit"  ];then
      cmd="systemctl stop $svcunit"
   elif [ -n "$svcjob"  ];then
      initctl status $svcjob | grep stop
      if [ "$?" = "0" ] ; then
         return 0
      else
         cmd="initctl stop $svcjob"
      fi
   elif [ -n "$svcd"  ];then
      cmd="service $svcd stop"
   fi
   if [ -z "$cmd"  ];then
      return 127
   fi
   echo $cmd
   #for the linux distributions with systemd support
   #In the chrooted env, the system management commands(start/stop/restart) will be ignored and the return code is 0
   #need to return the proper code in the chrooted scenario
   local retmsg
   retmsg=`$cmd 2>&1`
   retval=$?
   [ "$retval" = "0" ] && (echo "$retmsg" | grep -i "Running in chroot,\s*ignoring .*" >/dev/null 2>&1) && retval=1
   return $retval
}


function restartservice {
   local svcname=$1

   local retval
   specialservicemgr "$svcname" restart
   retval=$?
   if [ "$retval" != "127"  ]; then
      return $retval
   fi


   local cmd=
   local svcunit=`servicemap $svcname 1`
   local svcjob=`servicemap $svcname 2`
   local svcd=`servicemap $svcname 0`

   if [ -n "$svcunit"  ];then
      cmd="systemctl restart $svcunit"
   elif [ -n "$svcjob"  ];then
      initctl status $svcjob | grep stop
      if [ "$?" = "0" ];then
         cmd="initctl start $svcjob"
      else
         cmd="initctl restart $svcjob"
      fi
   elif [ -n "$svcd"  ];then
      cmd="service $svcd restart"
   fi

   if [ -z "$cmd"  ];then
      return 127
   fi

   #for the linux distributions with systemd support
   local retmsg
   retmsg=`$cmd 2>&1`
   retval=$?
   
   #If non 0 return code, display failure message
   [ "$retval" = "1" ] && echo "$retmsg"

   #In the chrooted env, the system management commands(start/stop/restart) will be ignored and the return code is 0
   #need to return the proper code in the chrooted scenario
   [ "$retval" = "0" ] && (echo "$retmsg" | grep -i "Running in chroot,\s*ignoring .*" >/dev/null 2>&1) && retval=1

   return $retval
}


function checkservicestatus {
   local svcname=$1

   local retval
   specialservicemgr "$svcname" status
   retval=$?
   if [ "$retval" != "127"  ]; then
      return $retval
   fi


   local svcunit=`servicemap $svcname 1`
   local svcjob=`servicemap $svcname 2`
   local svcd=`servicemap $svcname 0`

   local output=
   local retcode=3

   if [ -n "$svcunit"  ];then
      output=$(systemctl show --property=ActiveState $svcunit|awk -F '=' '{print $2}')
      if echo $output|grep -E -i "^active$";then
         retcode=0
      elif echo $output|grep -E -i "^inactive$";then
         retcode=1
      elif echo $output|grep -E -i "^failed$";then
         retcode=2
      elif echo $output|grep -E -i "^activating$";then
         retcode=17
      fi
   elif [ -n "$svcjob"  ];then
      output=$(initctl status $svcjob)
      if echo $output|grep -i "waiting";then
         retcode=2
      elif echo $output|grep -i "running";then
         retcode=0
      fi
   elif [ -n "$svcd"  ];then
      output=$(service $svcd status)
      retcode=$?
      echo $output
#      if echo $output|grep -E -i "(stopped|not running)";then
#         retcode=1
#      elif echo $output|grep -E -i "running";then
#         retcode=0
#      fi
   else
      retcode=127
   fi
#echo $svcunit-----$svcd
   return $retcode

}

function enableservice {
   local svcname=$1

   local retval
   specialservicemgr "$svcname" enable
   retval=$?
   if [ "$retval" != "127"  ]; then
      return $retval
   fi


   local cmd=
   local svcunit=`servicemap $svcname 1`
   local svcjob=`servicemap $svcname 2`
   local svcd=`servicemap $svcname 0`

   if [ -n "$svcunit"  ];then
      cmd="systemctl enable  $svcunit"
   elif [ -n "$svcjob"  ];then
      cmd="update-rc.d $svcjob defaults"
   elif [ -n "$svcd"  ];then
     command -v chkconfig >/dev/null 2>&1
     if [ $? -eq 0 ];then
        cmd="chkconfig $svcd on"
     else
        command -v update-rc.d >/dev/null 2>&1
        if [ $? -eq 0 ];then
           cmd="update-rc.d $svcd defaults"
        fi
     fi
   fi

   if [ -z "$cmd"  ];then
      return 127
   fi

   eval $cmd
}


function disableservice {
   local svcname=$1

   local retval
   specialservicemgr "$svcname" disable
   retval=$?
   if [ "$retval" != "127"  ]; then
      return $retval
   fi

   local cmd=
   local svcunit=`servicemap $svcname 1`
   local svcjob=`servicemap $svcname 2`
   local svcd=`servicemap $svcname 0`

   if [ -n "$svcunit"  ];then
      cmd="systemctl disable  $svcunit"
   elif [ -n "$svcjob"  ];then
      cmd="update-rc.d -f $svcd remove"
   elif [ -n "$svcd"  ];then
     command -v chkconfig >/dev/null 2>&1
     if [ $? -eq 0 ];then
        cmd="chkconfig $svcd off";
     else
        command -v update-rc.d >/dev/null 2>&1
        if [ $? -eq 0 ];then
           cmd="update-rc.d -f $svcd remove"
        fi
     fi
   fi

   if [ -z "$cmd"  ];then
      return 127
   fi

   eval $cmd
}

declare -a array_nic_params
declare -a array_extra_param_names
declare -a array_extra_param_values

# This function parse the NICEXTRAPARAMS into an array.
# Each arry element contains all the extra params for an ip
# For example:
#
#    NICEXTRAPARAMS="eth0!MTU=1500 sonething=x|MTU=1460,ib0!MTU=65520 CONNECTED_MODE=yes"
#    get_nic_extra_params $eth0 $NICEXTRAPARAMS
#  After the function is called:
#    array_nic_param[0]="MTU=1500 sonething=x"
#    array_nic_param[1]="MTU=1460"
function get_nic_extra_params() {
    nic=$1
    nic_extra=$2

    unset array_nic_params

    if [ ! "$nic_extra" ];then
        return
    fi
    old_ifs=$IFS
    IFS=$','
    array_conf_temp=($nic_extra)
    IFS=$old_ifs
    #echo "nic_extra=$nic_extra"

    i=0
    while [ $i -lt ${#array_conf_temp[@]} ]
    do
        token="${array_conf_temp[$i]}"
        D=
        if echo "$token" | grep "!"; then
            D="!"
        else
            D=":"
        fi
        key=`echo "$token" | cut -d"$D" -f 1`
        #echo "key=$key nic=$nic"
		if [ "$key" == "$nic" ]; then
			str_temp_value=`echo "$token" | cut -d"$D" -f 2`
            #echo "token=$token, str_temp_value=$str_temp_value"
			old_ifs=$IFS
			IFS=$'|'
			array_nic_params=($str_temp_value)
			IFS=$old_ifs
			return
		fi
		i=$((i+1))
    done
}

# This functions parse the extra parameters for an ip address of a nic
# Input is like this:
#     MTU=65520 something=yes
#     MTU=65520 something=yes;no;maybe
# After the function is called:
#     array_extra_param_names[0]="MTU"
#     array_extra_param_values[0]="65520"
#     array_extra_param_names[1]="something"
#     array_extra_param_values[1]="yes"  or array_extra_param_values[1]="yes no maybe"
#
function parse_nic_extra_params() {
    str_extra=$1

    unset array_extra_param_names
    unset array_extra_param_values

	old_ifs=$IFS
	IFS=$' '
	params_temp=($str_extra)
	IFS=$old_ifs
	k=0
	while [ $k -lt ${#params_temp[@]} ]
	do
		token2="${params_temp[$k]}"
		array_extra_param_names[$k]=`echo "$token2" | cut -d'=' -f 1`
                array_extra_param_values[$k]=`echo "$token2" | cut -d'=' -f 2- | sed 's,\;, ,g'`
		k=$((k+1))
	done
}

#####################################################################
#msgutil_r    : process messages from xcat postscripts
#description  : for a specified message, call this function to echo,
#               append to specified log file and log it remotely
#args         :
#               logserver: the hostname or ip addr of log server
#               msgtype:   the type of the message,
#                          valid values(debug,info,warning,err)
#               msgstr:    the string of the message  to process
#               logfile:   the path of the file to append the log
####################################################################
function msgutil_r {
   local logserver=$1
   local msgtype=$2
   local msgstr=$3
   local logfile=$4
   local logtag=$5

   if [ -z "$msgtype" ]; then
      msgtype="debug"
   fi
   if [ -z "$logtag" ]; then
      logtag="xcat"
   fi

   if [ -n "$logserver" ];then
       #In Ubuntu, there is a bug in some logger version that "-n" is ignored. The workaround is to specify the
       #"-u <some dummy file>"  option together with "-n"  option.
       #So far as we know, this bug exists in logger 2.20 shipped in ubuntu 14.04.4 and
       #has been fixed in logger 2.25 shipped in ubuntu 15.04. Since "-u" option won't break anything,
       #use "-u xxxx" for the logger versions under 2.25
        if [ -f /etc/os-release ] && cat /etc/os-release |grep -i NAME|grep -i Ubuntu>/dev/null 2>&1
        then
            eval $(logger -V 2>/dev/null | awk '{print $4}' | awk -F '.' '{printf("var1=%s; var2=%s",$1,$2)}')
            if [ $var1 -eq 2 ] && [ $var2 -lt 25 ]; then
                logger -u /tmp/ignored -n $logserver -t $logtag -p local4.$msgtype "$msgstr" >/dev/null 2>&1
            else
                logger -n $logserver -t $logtag -p local4.$msgtype "$msgstr" >/dev/null 2>&1
            fi
        else
            logger -n $logserver -t $logtag -p local4.$msgtype "$msgstr" >/dev/null 2>&1
        fi
      if [ "$?" != "0" ];then
         exec 3<>/dev/udp/$logserver/514 && logger -s -t $logtag -p local4.$msgtype "$msgstr" 1>&3  2>&1 && exec 3>&-
         if [ "$?" != "0" ];then
            # nc keeps reading until the server closes, and the caller waits for nc.
            # nmap-ncat applies -w only to the connect, so timeout bounds the idle read.
            logger -s -t $logtag -p local4.$msgtype "$msgstr" 2>&1|timeout 5 nc -w 2 $logserver 514 >/dev/null 2>&1
            if [ "$?" != "0" ];then
               logger -t $logtag -p local4.$msgtype "$msgstr"
            fi
         fi
      fi
   else
       logger -t $logtag -p local4.$msgtype "$msgstr"
   fi

   if [ -n "$logfile"  ]; then
      local logdir="$(dirname $logfile)"
      if [ ! -d "$logdir" ]; then
         mkdir -p "$logdir"
         touch "$logfile"
      fi

      #   echo "$msgstr" | tee -a $logfile
      #else
      echo "$(date) [$msgtype]: $logtag: $msgstr" >> $logfile
   fi

}



#####################################################################
#msgutil      : process messages from xcat postscripts
#description  : for a specified message, call this function to
#               echo,append to the specified file and log it
#args         :
#               msgtype:  the type of the message,
#                         valid values(debug,info,warning,err)
#               msgstr:   the string of the message  to process
#               logfile:  the path of the file to append the log
####################################################################
function msgutil {
   msgutil_r "" "$@"
}

function xcat_wait_for_processes_to_exit {
    local pidlist="$1"
    local max_wait="${2:-10}"
    local waited=0
    local alive
    local pid

    while [ $waited -lt $max_wait ]; do
        alive=0
        for pid in $pidlist; do
            if kill -0 $pid 2>/dev/null; then
                alive=1
            fi
        done
        if [ $alive -eq 0 ]; then
            return 0
        fi
        sleep 1
        waited=`expr $waited + 1`
    done

    return 1
}

function xcat_in_chroot {
    # curtin in-target runs the command as PID 1 of a new PID namespace with its own /proc.
    # The root comparison below then finds no chroot.
    case "$(cat "${XCAT_PROC:-/proc}/1/comm" 2>/dev/null)" in
    systemd | init) ;;
    *) return 0 ;;
    esac
    if command -v systemd-detect-virt >/dev/null 2>&1; then
        systemd-detect-virt --quiet --chroot
        return $?
    fi
    [ "$(stat -L -c %d:%i / 2>/dev/null)" != "$(stat -L -c %d:%i /proc/1/root/. 2>/dev/null)" ]
}

function xcat_restart_sshd_after_failed_service_restart {
    local sshd_cmd="${1:-/usr/sbin/sshd}"
    local PIDLIST

    # The Ubuntu installer runs the postscripts in a chroot of the target, beside its own sshd on
    # port 22. A second sshd cannot bind there. syncfiles runs after the first boot on these
    # nodes (defer_syncfiles_to_postboot), and the installed sshd starts at that boot.
    case "$OSVER" in
    ubuntu* | debian*)
        xcat_in_chroot && return 0
        ;;
    esac

    PIDLIST=`ps aux | grep -v grep | grep "/usr/sbin/sshd"|awk -F" " '{print $2}'|xargs`
    if [ -n "$PIDLIST" ]; then
        kill -9 $PIDLIST
        xcat_wait_for_processes_to_exit "$PIDLIST"
    fi

    # In the kickstart chroot, pam_systemd of the target reaches the installer logind through
    # the shared /run. The installer systemd then fails to start user@0.service.
    if xcat_in_chroot; then
        $sshd_cmd -o UsePAM=no
    else
        $sshd_cmd
    fi
}

function xcat_decode_credentials {
    sed -e 's/&lt;/</' -e 's/&gt;/>/' -e 's/&amp;/&/' \
        -e 's/&quot/"/' -e "s/&apos;/'/"
}

function xcat_filter_credentials {
    grep -E -v '</{0,1}xcatresponse>|</{0,1}serverdone>' |
        xcat_decode_credentials
}

function fetch_mypostscript {
    local postroot
    postroot=$1
    shift

    /$postroot/getpostscript.awk "$@" |
        egrep '<data>' |
        sed -e 's/<[^>]*>//g' |
        egrep -v '^ *$' |
        sed -e 's/^ *//' |
        sed -e 's/&lt;/</g' -e 's/&gt;/>/g' -e 's/&amp;/\&/g' \
            -e 's/&quot;/"/g' -e "s/&apos;/'/g" > /$postroot/mypostscript

    grep MASTER /$postroot/mypostscript
}
