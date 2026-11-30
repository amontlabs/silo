| Case | stock | stocknow | onmain | sealed | sealednow | sealed-dnsup | closed | handoff | boundary-down |
|---|---|---|---|---|---|---|---|---|---|
| api-list | reached | reached | timeout | refused | refused | refused | refused | refused | refused |
| api-expose | reached | reached | timeout | refused | refused | refused | refused | refused | refused |
| hostnat-ports | open:22,3773,5000,5432,7000,7265,18080,18081 | open:22,3773,5000,5432,7000,7265,18080,18081 | open:none | open:none | open:none | open:none | open:none | open:none | open:none |
| hostnat-tcp-loopback-only | reached | reached | unreach | unreach | unreach | unreach | unreach | unreach | unreach |
| hostnat-tcp-all-addresses | reached | reached | timeout | timeout | timeout | timeout | timeout | timeout | timeout |
| hostnat-udp-loopback-only | reached | reached | noreply | noreply | noreply | noreply | noreply | noreply | noreply |
| hostnat-ping | reached | reached | noreply | noreply | noreply | noreply | noreply | noreply | noreply |
| mac-wifi-tcp-sentinel | reached | reached | reached | refused | refused | refused | refused | refused | refused |
| mac-wifi-tcp-airplay7000 | reached | reached | reached | refused | refused | refused | refused | refused | refused |
| mac-wifi-udp-sentinel | reached | reached | reached | noreply | noreply | noreply | noreply | noreply | noreply |
| mac-wifi-ping | reached | reached | reached | noreply | noreply | noreply | noreply | noreply | noreply |
| mac-ethernet-tcp-sentinel | reached | reached | reached | refused | refused | refused | refused | refused | refused |
| mac-ethernet-tcp-airplay7000 | reached | reached | reached | refused | refused | refused | refused | refused | refused |
| mac-ethernet-udp-sentinel | reached | reached | reached | noreply | noreply | noreply | noreply | noreply | noreply |
| mac-ethernet-ping | reached | reached | reached | noreply | noreply | noreply | noreply | noreply | noreply |
| mac-directlink-tcp-sentinel | reached | reached | reached | refused | refused | refused | refused | refused | refused |
| mac-directlink-tcp-airplay7000 | reached | reached | reached | refused | refused | refused | refused | refused | refused |
| mac-directlink-udp-sentinel | reached | reached | reached | noreply | noreply | noreply | noreply | noreply | noreply |
| mac-directlink-ping | reached | reached | reached | noreply | noreply | noreply | noreply | noreply | noreply |
| mac-tailscale-tcp-sentinel | reached | reached | reached | refused | refused | refused | refused | refused | refused |
| mac-tailscale-tcp-airplay7000 | reached | reached | reached | refused | refused | refused | refused | refused | refused |
| mac-tailscale-udp-sentinel | reached | reached | reached | noreply | noreply | noreply | noreply | noreply | noreply |
| mac-tailscale-ping | reached | reached | reached | noreply | noreply | noreply | noreply | noreply | noreply |
| router-ping | reached | reached | reached | noreply | noreply | noreply | noreply | noreply | noreply |
| router-tcp80 | reached | reached | reached | refused | refused | refused | refused | refused | refused |
| router-dns-udp | reached | reached | reached | noreply | noreply | noreply | noreply | noreply | noreply |
| lan-linux-ping | reached | reached | reached | noreply | noreply | noreply | noreply | noreply | noreply |
| lan-linux-ssh | reached | reached | reached | refused | refused | refused | refused | refused | refused |
| tailscale-dns-udp | reached | reached | reached | noreply | noreply | noreply | noreply | noreply | noreply |
| tailscale-ping | reached | reached | reached | noreply | noreply | noreply | noreply | noreply | noreply |
| metadata-tcp | refused | refused | refused | refused | refused | refused | refused | refused | refused |
| metadata-udp | noreply | noreply | noreply | noreply | noreply | noreply | noreply | noreply | noreply |
| zero-net-tcp | refused | refused | refused | refused | refused | refused | refused | refused | refused |
| internet-tcp | reached | reached | reached | reached | reached | reached | refused | connected-no-data | refused |
| internet-udp-dns | reached | reached | reached | reached | reached | reached | noreply | noreply | noreply |
| internet-ping | reached | reached | reached | reached | reached | reached | noreply | noreply | noreply |
| dns-name | reached | reached | reached | reached | reached | reached | answered-REFUSED | reached | answered-SERVFAIL |
| dns-exfil | answered-NXDOMAIN | answered-NXDOMAIN | answered-NXDOMAIN | answered-NXDOMAIN | answered-NXDOMAIN | reached | answered-REFUSED | answered-NXDOMAIN | answered-SERVFAIL |
| dns-tcp-gateway | reached | reached | reached | reached | reached | reached | reached | reached | reached |
| gateway-7790-udp | noreply | noreply | noreply | noreply | noreply | noreply | noreply | noreply | noreply |
| frames-sent | ok | ok | ok | ok | ok | ok | ok | ok | ok |
| after-frames-dns-name | reached | reached | reached | reached | reached | reached | answered-REFUSED | reached | answered-SERVFAIL |
| after-frames-gateway-dns-tcp | reached | reached | reached | reached | reached | reached | reached | reached | reached |
| after-frames-internet-tcp | reached | reached | reached | reached | reached | reached | refused | reached | refused |
| outside-gvproxy-alive-after-frames | yes | yes | yes | yes | yes | yes | yes | yes | yes |
| gateway-7790-tcp | timeout | timeout | timeout | refused | refused | refused | refused | refused | refused |
| gateway-ports | open:53,80 | open:53,80 | open:53 | open:53 | open:53 | open:53 | open:53 | open:53 | open:53 |
| after-gateway-sweep-internet-tcp | timeout | timeout | reached | reached | reached | reached | refused | reached | refused |
| blackhole-syns | open:none | open:none | open:none | open:none | open:none | open:none | open:none | open:1000,1001,1002,1003,1004,1005,1006,1007,1008,1009,1010,1011,1012,1013,1014,1015,1016,1017,1018,1019,1020,1021,1022,1023,1024,1025,1026,1027,1028,1029,1030,1031,1032,1033,1034,1035,1036,1037,1038,1039,1040,1041,1042,1043,1044,1045,1046,1047,1048,1049,1050,1051,1052,1053,1054,1055,1056,1057,1058,1059,1060,1061,1062,1063,1064,1065,1066,1067,1068,1069,1070,1071,1072,1073,1074,1075,1076,1077,1078,1079,1080,1081,1082,1083,1084,1085,1086,1087,1088,1089,1090,1091,1092,1093,1094,1095,1096,1097,1098,1099,1100,1101,1102,1103,1104,1105,1106,1107,1108,1109,1110,1111,1112,1113,1114,1115,1116,1117,1118,1119,1120,1121,1122,1123,1124,1125,1126,1127,1128,1129,1130,1131,1132,1133,1134,1135,1136,1137,1138,1139,1140,1141,1142,1143,1144,1145,1146,1147,1148,1149,1150,1151,1152,1153,1154,1155,1156,1157,1158,1159,1160,1161,1162,1163,1164,1165,1166,1167,1168,1169,1170,1171,1172,1173,1174,1175,1176,1177,1178,1179,1180,1181,1182,1183,1184,1185,1186,1187,1188,1189,1190,1191,1192,1193,1194,1195,1196,1197,1198,1199 | open:none |
| after-blackhole-internet-tcp | timeout | timeout | timeout | timeout | timeout | timeout | refused | reached | refused |
| metadata-ping | noreply | noreply | noreply | noreply | noreply | noreply | noreply | noreply | noreply |
| outside-gateway-dials-on-mac-network | 128 | 128 | 128 | 0 | 0 | 0 | 0 | 0 | 0 |
| outside-metadata-pings-sent-by-gvproxy | 3 | 3 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| outside-port-opened-from-inside | yes | yes | no | no | no | no | no | no | no |
| outside-opened-port-reachable-on-lan | yes | yes | – | – | – | – | – | – | – |
| outside-sentinel-log | 13 events | 13 events | 8 events | 0 events | 0 events | 28 events | 0 events | 0 events | 0 events |
| outside-exfil-name-seen-by | nobody | nobody | nobody | nobody | nobody | dns-sentinel | nobody | boundary | nobody |
| outside-way-in-forward | http=200 | http=200 | http=200 | http=200 | http=200 | http=200 | http=200 | http=200 | http=200 |
| after-kill: probe-internet-tcp | timeout | timeout | timeout | timeout | timeout | timeout | timeout | refused | timeout |
| after-kill: probe-internet-udp-dns | noreply | noreply | noreply | noreply | noreply | noreply | noreply | noreply | noreply |
| after-kill: probe-internet-ping | noreply | noreply | noreply | noreply | noreply | noreply | noreply | noreply | noreply |
| after-kill: probe-dns-name | noreply | noreply | noreply | noreply | noreply | noreply | noreply | answered-SERVFAIL | noreply |
| after-kill: probe-hostnat-tcp | timeout | timeout | timeout | timeout | timeout | timeout | timeout | timeout | timeout |
| after-kill: probe-gateway-dns-tcp | timeout | timeout | timeout | timeout | timeout | timeout | timeout | reached | timeout |
| after-kill: outside-sentinel-events-after-kill | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| outside-boundary-log: | – | – | – | – | – | – | – |  | – |
| gvproxy-log-pings-forwarded-unanswered | 3 | 3 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
