# Ebook: Đường đi packet trong OVN/Open vSwitch qua 5 kịch bản Security Group

**Phạm vi:** OpenStack 2023.2, ML2/OVN, OVN 23.09, Open vSwitch dùng Linux kernel datapath (`datapath_type=system`), mạng tenant Geneve, Kolla-Ansible multinode.

**Mục tiêu:** Theo dõi từng packet từ guest OS qua tap, OVS kernel datapath, megaflow, upcall, `ovs-vswitchd`, OpenFlow pipeline, `conntrack`, Geneve và chassis đích; sau đó theo dõi chiều reply cho đến khi TCP session kết thúc hoặc lệnh `ping` kết thúc.

---

## 0. Hai hiệu chỉnh bắt buộc trước khi bắt đầu

### 0.1. Lỗi port 443/80 trong đề bài

Đề bài ghi:

- `curl http://VM-B:80`.
- Security Group egress của VM-A chỉ allow TCP destination port `443`.

Nếu giữ nguyên đúng từng chữ, **cả kịch bản TCP 1, 2 và 3 đều dừng ngay tại VM-A**: TCP SYN có `tcp.dst=80`, không match rule `tcp.dst=443`, nên bị drop trước khi đi qua Geneve. Khi đó không thể quan sát khác biệt giữa stateful và stateless ở VM-B.

Để phân tích đúng ý đồ của năm kịch bản, tài liệu này chuẩn hóa:

```text
VM-A curl http://10.0.0.20:80
VM-A egress allow TCP dst 10.0.0.20 port 80
VM-B ingress allow TCP src 10.0.0.10 port 80
```

### 0.2. Loại bỏ default egress rules

Để kết quả dự kiến của kịch bản 2, 3 và 5 có ý nghĩa, tài liệu giả định:

> Mọi default egress rule do Neutron tạo sẵn đã được xóa. Mỗi Security Group chỉ chứa đúng rule được liệt kê trong từng kịch bản.

Đây là điều kiện quan trọng. Nếu VM-B stateless vẫn giữ `egress any-any`, SYN/ACK hoặc ICMP Echo Reply có thể rời VM-B; khi VM-A stateful, conntrack của VM-A có thể nhận diện reply và cho phép nó vào. Khi đó kịch bản 2 và 5 có thể thành công, trái với mục tiêu kiểm chứng của đề bài.

---

## 1. Topology chung cho cả năm kịch bản

Mỗi kịch bản là một setup mới hoàn toàn:

- Xóa các datapath megaflow liên quan hoặc dùng flow tuple mới chưa từng xuất hiện.
- Không có conntrack entry của session trước.
- OpenFlow đã hội tụ trước khi traffic bắt đầu.
- Không kế thừa cache, `recirc_id` hoặc CT state từ ví dụ trước.

```text
                         Geneve underlay
              172.22.15.11             172.22.15.12
             +------------+            +------------+
             |  chassisA  |============|  chassisB  |
             |            |            |            |
VM-A         |   br-int   |            |   br-int   |         VM-B
10.0.0.10 ---| tap-A      |            |      tap-B |--- 10.0.0.20
             +------------+            +------------+

Logical_Switch: LS-WEB
Datapath_Binding tunnel_key (ví dụ): 0x2a
Port_Binding VM-A tunnel_key (ví dụ): 0x11
Port_Binding VM-B tunnel_key (ví dụ): 0x12
```

Các giá trị `0x2a`, `0x11`, `0x12` chỉ dùng để minh họa. Giá trị thật phải đọc từ Southbound DB.

### 1.1. Vai trò của `Datapath_Binding`, `metadata` và Geneve

Một row `Datapath_Binding` đại diện cho `LS-WEB`. `Datapath_Binding.tunnel_key` là logical datapath identifier.

Trên local chassis, OVN dùng OpenFlow fields:

```text
metadata = Datapath_Binding.tunnel_key
reg14    = logical ingress port key
reg15    = logical egress port key
```

Khi packet đi qua Geneve:

```text
Geneve VNI                 = logical datapath key
Geneve OVN option/TLV      = logical ingress port + logical egress port
```

ChassisB đọc tunnel metadata để tiếp tục **logical egress pipeline** của cùng Logical_Switch; nó không chạy lại toàn bộ logical ingress pipeline của VM-A.

### 1.2. CT Zone minh họa

OVN cấp CT Zone cục bộ trên từng chassis. Ví dụ:

```text
chassisA:
    CT Zone của VM-A = 1001

chassisB:
    CT Zone của VM-B = 2001
```

Hai zone không cần giống nhau. Khi cả hai Security Group đều stateful, cùng một end-to-end TCP session có thể có:

```text
conntrack entry trong zone 1001 trên chassisA
conntrack entry trong zone 2001 trên chassisB
```

Hai entry phục vụ hai policy boundary khác nhau:

- Zone VM-A: policy `from-lport` khi packet rời VM-A và policy `to-lport` khi reply đi vào VM-A.
- Zone VM-B: policy `to-lport` khi request đi vào VM-B và policy `from-lport` khi reply rời VM-B.

### 1.3. `ovn-controller` có xử lý từng packet không?

Không.

Chuỗi control plane diễn ra trước khi traffic bắt đầu:

```text
Neutron Security Group
        |
        v
OVN NB ACL
        |
        v
ovn-northd tạo Southbound Logical_Flow
        |
        v
ovn-controller trên từng chassis compile Logical_Flow
        |
        v
OpenFlow flow_mod gửi vào ovs-vswitchd/br-int
```

Trong lúc packet chạy:

```text
kernel datapath MISS
        |
        v
upcall đến ovs-vswitchd
        |
        v
ovs-vswitchd chạy OpenFlow đã được ovn-controller cài
```

`ovn-controller` không được gọi vào slow path của từng packet. Nó chỉ quay lại câu chuyện khi topology, ACL, Port_Binding hoặc Logical_Flow thay đổi và cần cập nhật OpenFlow.

### 1.4. OpenFlow table, `next`, `resubmit` và logical stages

OVN SB dùng `Logical_Flow.pipeline`, `table_id`, `priority`, `match`, `actions`. `ovn-controller` chuyển chúng thành OpenFlow tables trên `br-int`.

Các stage quan trọng trong tài liệu này được gọi theo tên logic:

```text
physical table 0
ls_in_port_sec_l2/ip
ls_in_pre_acl
ls_in_pre_stateful
ls_in_acl
ls_in_stateful
ls_in_l2_lkup

ls_out_pre_acl
ls_out_pre_stateful
ls_out_acl
ls_out_stateful
ls_out_port_sec_ip/l2
physical logical-to-physical output
```

Trong `Logical_Flow`, action `next;` chuyển sang logical table kế tiếp. Sau khi compile, OpenFlow thường dùng `resubmit(,17)` hoặc instruction tương đương để tìm rule ở table khác.

`resubmit` không output packet. Nó yêu cầu `ovs-vswitchd`/OpenFlow pipeline tìm matching rule trong table được chỉ định, chạy actions của rule đó, rồi quay lại action list hiện tại nếu còn action tiếp theo.

### 1.5. Ba loại flow phải tách biệt

#### Logical_Flow

Policy trung gian trong OVN SB do `ovn-northd` tạo.

#### OpenFlow flow

Policy thực thi trong `ovs-vswitchd`; có table, priority, wildcard và actions.

#### Datapath flow / megaflow

Cache thực thi trong Linux kernel datapath; chỉ có key + mask + actions, không có OpenFlow priority và không có nhiều table.

### 1.6. Packet đầu tiên: cache miss và upcall

```text
packet vào OVS vport
      |
      v
kernel extract flow key
      |
      v
lookup datapath megaflow
      |
      +-- HIT  -> kernel chạy actions
      |
      +-- MISS -> Netlink upcall đến ovs-vswitchd
                       |
                       v
                 chạy OpenFlow pipeline
                       |
                       v
                 tính ODP actions
                       |
                       v
                 cài megaflow vào kernel
                       |
                       v
                 execute packet hiện tại
```

Packet đầu tiên không bị bỏ. `ovs-vswitchd` vừa cài cache cho packet sau, vừa trả actions để kernel xử lý chính packet gây miss.

### 1.7. Bitmask partitioning của megaflow

Một megaflow gồm:

```text
key
mask
actions
```

Quy tắc mask:

```text
mask bit = 1  -> bit tương ứng phải match chính xác
mask bit = 0  -> don't care
```

`ovs-vswitchd` xây mask từ:

- Các fields mà những OpenFlow rules trên đường đi đã đọc.
- Các fields cần dùng để loại trừ rule priority cao hơn.
- Các dependencies của actions, conntrack, tunnel và recirculation.

Ví dụ Security Group chỉ phân biệt TCP destination port 80; megaflow có thể không cần exact-match source ephemeral port. Nó cũng có thể dùng partial bitmask thay vì `/16` exact. OVS tutorial đưa ví dụ `tp_dst=0x0/0xf000`: chỉ bốn bit cao của TCP destination port tham gia match.

Trong Linux kernel datapath, packet key được áp dụng lần lượt với các masks/subsets phù hợp để tìm wildcarded datapath flow. Không nên gọi đây là OpenFlow priority lookup. Tuple Space Search/DPCLS chủ yếu là thuật ngữ cho userspace datapath; môi trường `datapath_type=system` dùng Linux kernel datapath.

### 1.8. `ct()` và `recirc_id`

Ở OpenFlow level, OVN compile stateful processing thành logic tương đương:

```text
ct(table=17,zone=1001)
```

Ở datapath level, đường đi thường được biểu diễn:

```text
megaflow pre-CT
    actions: ct(zone=1001), recirc(0xA101)

megaflow post-CT cho SYN đầu tiên
    match: recirc_id=0xA101, ct_state=+trk+new, ct_zone=1001
    actions: ct(commit,zone=1001), set Geneve metadata, output:5
```

`recirc_id` là continuation identifier nội bộ của OVS. Nó không phải port, không phải Logical_Flow table ID và không được truyền qua Geneve.

### 1.9. Stateful và stateless Security Group trong OVN

Neutron ML2/OVN ánh xạ:

```text
Security Group stateful=true
    -> OVN ACL action allow-related

Security Group stateful=false
    -> OVN ACL action allow-stateless
```

`allow-related` dùng conntrack và tự động cho phép return/related traffic của connection đã được allow.

`allow-stateless` cho phép packet hiện tại nhưng bỏ qua connection tracking cho ACL đó. Nó không tạo automatic return permission.

## 1.10. Bộ giá trị cụ thể dùng xuyên suốt ebook

Mỗi ví dụ dùng một bộ table ID, CT Zone và `recirc_id` cụ thể để người đọc có thể nối từng OpenFlow rule với từng megaflow và từng lần upcall.

```text
Logical_Switch LS-WEB:
    Datapath_Binding.tunnel_key = 0x2a

VM-A:
    Port_Binding.tunnel_key = 0x11
    tap-A ofport             = 7
    CT Zone                  = 1001

VM-B:
    Port_Binding.tunnel_key = 0x12
    tap-B ofport             = 8
    CT Zone                  = 2001

Geneve trên chassisA:
    ofport tới chassisB = 5

Geneve trên chassisB:
    ofport tới chassisA = 6
```

Các table ID dưới đây là một bản đồ giảng dạy cố định. Nó cho phép tài liệu nói rõ packet match rule nào và `resubmit` tới table nào. Trên hệ thống thật, table number có thể khác do phiên bản, build và feature layout. Tên logical stage và semantics của match/action mới là phần phải đối chiếu.

```text
table 0  : physical ingress
table 8  : logical ingress Port Security
table 16 : logical ingress pre-ACL
table 17 : logical ingress ACL
table 18 : logical ingress stateful commit
table 19 : logical ingress L2 lookup
table 32 : remote physical output

table 40 : logical egress pre-ACL
table 41 : logical egress ACL
table 42 : logical egress stateful commit
table 64 : local physical output
```

## 1.11. OpenFlow đã tồn tại trước khi packet đầu tiên xuất hiện

`ovn-controller` không chờ packet đầu tiên rồi mới tạo policy. Trước khi chạy `curl` hoặc `ping`, nó đã đọc `Logical_Flow`, `Port_Binding`, `Datapath_Binding`, CT Zone mapping và local interface state, sau đó cài OpenFlow vào `br-int`.

Dưới đây là bộ OpenFlow rút gọn nhưng cụ thể cho một stateful TCP flow từ VM-A tới VM-B. Từng scenario phía sau sẽ nói rõ rule nào được giữ lại, rule nào bị thay bằng `allow-stateless`, và rule nào trở thành default drop.

### 1.11.1. ChassisA: packet đi từ local VM-A vào logical ingress pipeline

```text
A-OF-01
table=0, priority=100, in_port=7
actions=load:0x2a->metadata,
        load:0x11->reg14,
        load:1001->reg13[0..15],
        resubmit(,8)
```

Ý nghĩa:

```text
in_port=7   xác định packet đến từ tap-A
metadata    xác định Logical_Switch LS-WEB
reg14       xác định logical inport VM-A
reg13       mang CT Zone 1001 của VM-A
resubmit 8  bắt đầu logical ingress processing
```

```text
A-OF-02
table=8, priority=200,
metadata=0x2a, reg14=0x11,
dl_src=MAC-A, ip, nw_src=10.0.0.10
actions=resubmit(,16)
```

Rule này thực hiện phần Port Security cần thiết cho packet IPv4 của VM-A. Packet có source MAC hoặc source IP giả mạo không match rule này và sẽ rơi vào flow drop có priority thấp hơn.

```text
A-OF-03
table=16, priority=100,
metadata=0x2a, reg14=0x11, ip, ct_state=-trk
actions=ct(table=17,zone=reg13[0..15])
```

Đây là OpenFlow rule đầu tiên đưa packet vào conntrack. `table=17` là OpenFlow table mà packet tracked phải tiếp tục sau khi conntrack lookup hoàn tất. Ở datapath level, `ovs-vswitchd` cấp một `recirc_id` cụ thể để biểu diễn điểm tiếp tục này. Trong kịch bản 1, original direction trên chassisA dùng `recirc_id=0xA101`.

```text
A-OF-04
table=17, priority=2100,
metadata=0x2a, reg14=0x11,
ct_state=+trk+new, ip, nw_dst=10.0.0.20, tcp, tp_dst=80
actions=load:1->reg0[1],resubmit(,18)
```

Rule này đại diện cho ACL `allow-related` egress của VM-A. `reg0[1]=1` là commit hint trong mô hình giảng dạy này. Packet chỉ đến được rule commit vì Security Group đã allow packet mới.

```text
A-OF-05
table=17, priority=2000,
metadata=0x2a, ct_state=+trk+est
actions=resubmit(,19)
```

Rule này là automatic allow cho packet established của connection đã được stateful policy cho phép. Nó không tạo connection mới.

```text
A-OF-06
table=18, priority=100, reg0[1]=1
actions=ct(commit,zone=reg13[0..15]),resubmit(,19)
```

Đây là rule commit. Action list không chỉ có `output`. Nó gọi conntrack để tạo hoặc cập nhật entry, sau đó tiếp tục sang L2 lookup. Nếu ACL ở table 17 không allow packet, `reg0[1]` không được set, packet không match A-OF-06 và không được commit.

```text
A-OF-07
table=19, priority=200, metadata=0x2a, dl_dst=MAC-B
actions=load:0x12->reg15,resubmit(,32)
```

Rule này chọn VM-B làm logical outport.

```text
A-OF-08
table=32, priority=200, metadata=0x2a, reg15=0x12
actions=set_field:0x2a->tun_id,
        load logical inport 0x11 vào OVN Geneve metadata,
        load logical outport 0x12 vào OVN Geneve metadata,
        output:5
```

Đây mới là action output rời chassisA. Packet đã qua Port Security, Security Group, conntrack lookup, ACL allow, conntrack commit và L2 lookup trước khi được output ra Geneve ofport 5.

### 1.11.2. ChassisB: packet từ Geneve đi vào logical egress pipeline của VM-B

```text
B-OF-01
table=0, priority=100,
in_port=6, tun_id=0x2a, OVN-outport=0x12
actions=load:0x2a->metadata,
        load:0x11->reg14,
        load:0x12->reg15,
        load:2001->reg13[0..15],
        resubmit(,40)
```

Packet không chạy lại logical ingress pipeline của VM-A. ChassisB khôi phục logical datapath, logical inport và logical outport từ Geneve metadata, rồi đi thẳng vào logical egress pipeline dành cho VM-B.

```text
B-OF-02
table=40, priority=100,
metadata=0x2a, reg15=0x12, ip, ct_state=-trk
actions=ct(table=41,zone=reg13[0..15])
```

Trong kịch bản 1, request direction trên chassisB dùng `recirc_id=0xB101`.

```text
B-OF-03
table=41, priority=2100,
metadata=0x2a, reg15=0x12,
ct_state=+trk+new, ip, nw_src=10.0.0.10, tcp, tp_dst=80
actions=load:1->reg0[1],resubmit(,42)
```

Đây là ACL ingress `allow-related` của VM-B.

```text
B-OF-04
table=41, priority=2000,
metadata=0x2a, reg15=0x12, ct_state=+trk+est
actions=resubmit(,64)
```

Đây là automatic established allow ở logical egress pipeline.

```text
B-OF-05
table=42, priority=100, reg0[1]=1
actions=ct(commit,zone=reg13[0..15]),resubmit(,64)
```

```text
B-OF-06
table=64, priority=200, metadata=0x2a, reg15=0x12
actions=output:8
```

Rule cuối output packet vào tap-B ofport 8.

### 1.11.3. Reverse direction sử dụng cùng policy state nhưng một OpenFlow path khác

SYN/ACK từ VM-B bắt đầu tại `tap-B`, nên nó không match B-OF-01. Nó match local ingress rule của VM-B:

```text
B-OF-07
table=0, priority=100, in_port=8
actions=load:0x2a->metadata,
        load:0x12->reg14,
        load:2001->reg13[0..15],
        resubmit(,8)
```

Sau Port Security, rule stateful pre-ACL gọi:

```text
B-OF-08
table=16, priority=100,
metadata=0x2a, reg14=0x12, ip, ct_state=-trk
actions=ct(table=17,zone=reg13[0..15])
```

Trong kịch bản 1, reply direction trên chassisB dùng `recirc_id=0xB102`. Conntrack trả `+trk+est+rpl`, nên packet match:

```text
B-OF-09
table=17, priority=2000, ct_state=+trk+est+rpl
actions=resubmit(,19)
```

Sau L2 lookup chọn VM-A, packet match remote output rule và đi ra Geneve ofport 6.

Trên chassisA, reverse tunnel packet match:

```text
A-OF-09
table=0, priority=100,
in_port=5, tun_id=0x2a, OVN-outport=0x11
actions=load:0x2a->metadata,
        load:0x12->reg14,
        load:0x11->reg15,
        load:1001->reg13[0..15],
        resubmit(,40)
```

Logical egress pre-ACL gọi conntrack zone 1001. Trong kịch bản 1, continuation cụ thể là `recirc_id=0xA102`. Sau lookup, packet `+trk+est+rpl` match automatic allow và cuối cùng match:

```text
A-OF-10
table=64, priority=200, metadata=0x2a, reg15=0x11
actions=output:7
```

## 1.12. OpenFlow rule và megaflow không phải cùng một đối tượng

Ví dụ A-OF-01 tới A-OF-08 là nhiều OpenFlow rules ở nhiều tables. Packet đầu tiên đi qua chúng trong `ovs-vswitchd` slow path. Sau khi translation hoàn tất, kernel không nhận tám OpenFlow rules. Kernel nhận một hoặc nhiều datapath megaflows với action list đã được rút gọn.

Pre-CT megaflow có thể được trình bày ở dạng chuẩn hóa như sau:

```text
A-M1 key/mask:
    recirc_id = 0x0 / 0xffffffff
    in_port   = 7   / 0xffffffff
    eth_type  = IPv4 / exact
    ip_proto  = TCP  / exact
    ip_dst    = 10.0.0.20 / 255.255.255.255
    tcp_dst   = 80 / 0xffff
    tcp_src   = 0  / 0x0000
    ct_state  = 0  / 0x00000000

actions:
    ct(zone=1001)
    recirc(0xA101)
```

`tcp_src=0/0x0000` không có nghĩa source port bằng 0. Mask bằng 0 nghĩa source port không tham gia match megaflow này. Nhiều client source ports khác nhau có thể hit cùng A-M1 nếu tất cả fields có mask khác 0 đều giống nhau.

Post-CT megaflow có mask khác:

```text
A-M2 key/mask:
    recirc_id = 0xA101 / 0xffffffff
    ct_zone   = 1001   / 0xffff
    ct_state  = +trk+new / mask các bit trk,new
    metadata  = 0x2a / exact hoặc dependency tương đương
    ip_dst    = 10.0.0.20 / exact
    tcp_dst   = 80 / exact

actions:
    ct(commit,zone=1001)
    set Geneve metadata
    output:5
```

Hai flow này nằm ở hai mask partitions khác nhau vì shape của masks khác nhau. Pre-CT flow không cần match `ct_state`, còn post-CT flow phải phân biệt `+new`, `+est` và reply direction. Đây là lý do một TCP session có thể tạo thêm megaflow khi state chuyển từ `+new` sang `+est`.

## 1.13. Conntrack state phải được đọc ở hai lớp

Có hai khái niệm dễ bị trộn lẫn.

### 1.13.1. OpenFlow `ct_state`

Đây là metadata gắn với packet sau `ct()` lookup:

```text
-trk              packet chưa được lookup
+trk+new          packet đã lookup, thuộc connection mới hoặc chưa established
+trk+est          packet thuộc connection đã established, original direction
+trk+est+rpl      packet thuộc connection đã established, reply direction
+trk+rel          packet related tới connection khác
+trk+inv          packet invalid theo conntrack
```

### 1.13.2. Internal TCP state trong conntrack entry

Đây là state machine được lưu trong conntrack table:

```text
chỉ thấy SYN original     : thường ở SYN_SENT
đã thấy SYN/ACK reply     : chuyển qua trạng thái handshake hai chiều
đã thấy ACK thứ ba        : ESTABLISHED
đã thấy FIN               : FIN_WAIT, CLOSE_WAIT hoặc trạng thái đóng tương ứng
đóng hoàn tất             : TIME_WAIT rồi entry hết hạn
```

Tên internal state hiển thị có thể khác một chút theo kernel và tool dump. Điều quan trọng là không được đồng nhất `ct_state=+trk+est` với chuỗi TCP state hiển thị trong conntrack table. `ct_state` là classification của packet hiện tại. Internal TCP state là state dài hạn của entry.

### 1.13.3. Tại sao phải lookup trước rồi mới commit

```text
packet chưa track
    |
    v
A-OF-03 gọi ct(zone=1001)
    |
    v
conntrack lookup không tìm thấy entry
    |
    v
packet quay lại với +trk+new
    |
    v
A-OF-04 kiểm tra Security Group
    |
    +-- không allow: drop, không commit
    |
    +-- allow: set commit hint
                 |
                 v
             A-OF-06 gọi ct(commit)
                 |
                 v
             entry được tạo
                 |
                 v
             packet mới được output
```

Security Group không gửi packet trực tiếp vào tap hoặc Geneve. Security Group chọn một action path. Với stateful allow, action path bao gồm conntrack lookup, ACL decision, conntrack commit, rồi mới tới L2 output.

---

# 2. Kịch bản 1: TCP/HTTP, cả VM-A và VM-B đều stateful

## 2.1. Security Group setup

Chỉ các rule sau tồn tại:

```text
SG-A: stateful=true
    egress TCP dst=10.0.0.20 dst_port=80

SG-B: stateful=true
    ingress TCP src=10.0.0.10 dst_port=80
```

Không có reverse rule thủ công. Return traffic được phép nhờ `allow-related` và conntrack.

VM-B đã chạy web service:

```text
listen 10.0.0.20:80
HTTP/1.1 200 OK
body: hello VM-A
```

VM-A chạy:

```bash
curl http://10.0.0.20/
```

Giả sử guest TCP stack chọn source port `53172`.

## 2.2. Trạng thái fresh-new và inventory OpenFlow

```text
chassisA:
    không có megaflow cho tuple 10.0.0.10:53172 -> 10.0.0.20:80
    không có conntrack entry trong zone 1001

chassisB:
    không có megaflow cho tuple này
    không có conntrack entry trong zone 2001
```

OpenFlow đã có trước packet đầu tiên. Các rule quan trọng được dùng trong kịch bản này là:

```text
chassisA original direction:
    A-OF-01  table 0   local tap-A -> metadata/reg14/reg13 -> table 8
    A-OF-02  table 8   Port Security pass -> table 16
    A-OF-03  table 16  ct_state=-trk -> ct(table=17,zone=1001)
    A-OF-04  table 17  +trk+new TCP/80 allow-related -> commit hint
    A-OF-06  table 18  ct(commit,zone=1001) -> table 19
    A-OF-07  table 19  MAC-B -> reg15=0x12
    A-OF-08  table 32  Geneve output ofport 5

chassisB request direction:
    B-OF-01  table 0   Geneve input -> metadata/reg14/reg15/reg13 -> table 40
    B-OF-02  table 40  ct_state=-trk -> ct(table=41,zone=2001)
    B-OF-03  table 41  +trk+new TCP/80 allow-related -> commit hint
    B-OF-05  table 42  ct(commit,zone=2001) -> table 64
    B-OF-06  table 64  output tap-B ofport 8

reply direction:
    B-OF-07/B-OF-08/B-OF-09 xử lý SYN/ACK từ tap-B
    A-OF-09 và A-OF-10 xử lý SYN/ACK từ Geneve vào tap-A
```

Khi kernel miss, `ovs-vswitchd` không nói packet không match OpenFlow. Kernel miss chỉ nói chưa có datapath megaflow. Sau upcall, `ovs-vswitchd` vẫn có thể match toàn bộ chuỗi OpenFlow ở trên và từ chuỗi đó tạo megaflow.

## 2.3. TCP SYN: VM-A -> VM-B

### Bước 1: Guest OS tạo SYN

VM-A tạo:

```text
10.0.0.10:53172 -> 10.0.0.20:80
TCP flags=SYN
```

Packet đi từ vNIC VM-A vào `tap-A`.

### Bước 2: Kernel datapath chassisA extract flow key

```text
recirc_id=0
in_port=tap-A
eth_src=MAC-A
eth_dst=MAC-B
eth_type=IPv4
ip_src=10.0.0.10
ip_dst=10.0.0.20
ip_proto=TCP
tcp_src=53172
tcp_dst=80
tcp_flags=SYN
ct_state=untracked
```

### Bước 3: Megaflow lookup #1 trên chassisA: MISS

Không có datapath flow phù hợp, nên kernel tạo upcall đến `ovs-vswitchd` trên chassisA.

### Bước 4: `ovs-vswitchd` match A-OF-01 trong physical table 0

Upcall mang `in_port=7`. `ovs-vswitchd` tra table 0 và match A-OF-01. Rule nạp:

```text
metadata = 0x2a      # Datapath_Binding của LS-WEB
reg14    = 0x11      # Port_Binding VM-A, logical inport
reg15    = 0         # chưa biết logical outport
```

Action cuối của A-OF-01 là `resubmit(,8)`. Packet chưa rời switch. Nó chỉ chuyển từ physical ingress table sang logical ingress Port Security table.

### Bước 5: Packet match A-OF-02 trong Port Security của VM-A

Các stage `ls_in_port_sec_*` kiểm tra:

```text
eth.src == MAC-A
ip4.src == 10.0.0.10
inport == VM-A
```

Packet hợp lệ.

### Bước 6: Packet match A-OF-03 trong stateful pre-ACL

Vì SG-A có `allow-related`, packet IP untracked match A-OF-03:

```text
table=16
match: metadata=0x2a,reg14=0x11,ip,ct_state=-trk
actions: ct(table=17,zone=reg13[0..15])
```

`reg13[0..15]=1001`, vì A-OF-01 đã nạp CT Zone của VM-A.

### Bước 7: `ovs-vswitchd` tạo continuation cụ thể 0xA101

OpenFlow action `ct(table=17,zone=1001)` yêu cầu packet sau lookup phải tiếp tục ở table 17. Khi dịch sang datapath actions, `ovs-vswitchd` cấp `recirc_id=0xA101` cho đúng continuation này. Không còn placeholder.

### Bước 8: Tạo megaflow A-M1: pre-CT original direction

```text
A-M1
match:
    recirc_id=0
    in_port=tap-A
    eth_type=IPv4
    ip_proto=TCP
    ip_dst=10.0.0.20
    tcp_dst=80
    ... mask cần thiết ...

actions:
    ct(zone=1001)
    recirc(0xA101)
```

`tcp_src=53172` không nhất thiết phải nằm trong mask nếu OpenFlow policy không đọc source port.

### Bước 9: Kernel cài A-M1 và chạy conntrack lookup

Conntrack zone 1001 chưa có entry:

```text
orig=10.0.0.10:53172 -> 10.0.0.20:80
```

Kết quả:

```text
ct_state=+trk+new
ct_zone=1001
```

### Bước 10: Recirculation lookup #2 trên chassisA: MISS

Packet quay lại kernel datapath với:

```text
recirc_id=0xA101
ct_state=+trk+new
ct_zone=1001
```

Chưa có post-CT megaflow nên kernel upcall lần hai đến `ovs-vswitchd`.

### Bước 11: Packet match A-OF-04 trong table 17

`recirc_id=0xA101` đưa slow path trở lại đúng continuation của `ct(table=17)`. Packet match:

```text
from-lport
inport == VM-A
ip4.dst == 10.0.0.20
tcp.dst == 80
ct.new == 1
action = allow-related
```

ACL cho phép packet mới và nạp `reg0[1]=1`. Đây chỉ là commit hint. Conntrack entry chưa được tạo cho tới khi packet match A-OF-06.

### Bước 12: Packet match A-OF-06 và `ovs-vswitchd` thêm `ct(commit)` vào datapath actions

A-OF-06 có:

```text
actions=ct(commit,zone=1001),resubmit(,19)
```

Ở thời điểm slow path translation này, conntrack entry chưa được kernel tạo. `ovs-vswitchd` chỉ xác định rằng action list trả về kernel phải chứa `ct(commit,zone=1001)`. Sau đó `resubmit(,19)` tiếp tục OpenFlow và packet match A-OF-07.

### Bước 13: A-OF-07 xác định VM-B là outport

`ls_in_l2_lkup` match destination MAC/IP mapping và đặt:

```text
reg15 = 0x12
outport = VM-B
```

Vì VM-B nằm trên chassisB, logical output phải đi qua Geneve.

A-OF-07 resubmit tới table 32 và packet match A-OF-08. `ovs-vswitchd` rút gọn toàn bộ phần post-CT thành megaflow A-M2.

### Bước 14: Tạo megaflow A-M2: post-CT new + commit + tunnel output

```text
A-M2
match:
    recirc_id=0xA101
    ct_zone=1001
    ct_state=+trk+new
    metadata=0x2a hoặc dependency tương đương
    ip_dst=10.0.0.20
    tcp_dst=80
    ...

actions:
    ct(commit,zone=1001)
    set Geneve VNI=0x2a
    set OVN TLV(inport=0x11,outport=0x12)
    output:5
```

`ovs-vswitchd` cài A-M2 vào kernel rồi yêu cầu kernel execute chính packet SYN đang gây miss. Kernel thực hiện action theo thứ tự:

```text
1. ct(commit,zone=1001)
2. tạo conntrack entry:
       orig  = 10.0.0.10:53172 -> 10.0.0.20:80
       reply = 10.0.0.20:80 -> 10.0.0.10:53172
       internal TCP state = SYN_SENT
3. nạp Geneve VNI và OVN metadata
4. output ofport 5
```

Đây là điểm packet thật sự được commit. OpenFlow rule A-OF-06 chỉ mô tả policy. Datapath action trong A-M2 mới được kernel thực thi.

### Bước 15: SYN đi qua underlay

Wire Geneve packet mang:

```text
outer src=172.22.15.11
outer dst=172.22.15.12
VNI=0x2a
OVN TLV inport=0x11 outport=0x12
inner TCP SYN 10.0.0.10:53172 -> 10.0.0.20:80
```

## 2.4. TCP SYN tới chassisB

### Bước 16: Kernel chassisB decapsulate Geneve

Kernel nhận packet trên Geneve vport, bỏ outer headers và giữ tunnel metadata trong flow key.

### Bước 17: Megaflow lookup #1 trên chassisB: MISS

Không có flow cho tunnel tuple này nên upcall tới `ovs-vswitchd` chassisB.

### Bước 18: Packet match B-OF-01 trong physical table 0

```text
metadata = 0x2a
reg14    = 0x11
reg15    = 0x12
```

Vì outport đã biết và packet đến từ tunnel, OpenFlow resubmit trực tiếp vào **logical egress pipeline** cho VM-B.

### Bước 19: Packet match B-OF-02 và đi vào CT Zone 2001

B-OF-01 đã nạp `reg13[0..15]=2001` rồi `resubmit(,40)`. Packet untracked match B-OF-02:

```text
ct(table=41,zone=2001)
```

`ovs-vswitchd` cấp continuation `recirc_id=0xB101`.

### Bước 20: Tạo megaflow B-M1: pre-CT request vào VM-B

```text
B-M1
match:
    recirc_id=0
    in_port=geneve-from-chassisA
    tunnel VNI/TLV phù hợp
    ip_proto=TCP
    ip_src=10.0.0.10
    ip_dst=10.0.0.20
    tcp_dst=80
    ...

actions:
    ct(zone=2001)
    recirc(0xB101)
```

### Bước 21: Conntrack chassisB trả `+trk+new`

Zone 2001 chưa có entry, nên:

```text
ct_state=+trk+new
ct_zone=2001
```

### Bước 22: Recirculation lookup #2 trên chassisB: MISS

Kernel upcall lần hai với `recirc_id=0xB101`.

### Bước 23: Packet match B-OF-03 trong table 41

Logical `to-lport` ACL:

```text
outport == VM-B
ip4.src == 10.0.0.10
tcp.dst == 80
ct.new == 1
action = allow-related
```

B-OF-03 nạp commit hint và resubmit table 42. Packet match B-OF-05.

### Bước 24: Packet match B-OF-05 và `ovs-vswitchd` thêm commit action

B-OF-05 thêm `ct(commit,zone=2001)` vào datapath actions rồi resubmit table 64. Packet match B-OF-06. Entry vẫn chưa được tạo cho tới khi kernel execute B-M2 ở bước kế tiếp.

### Bước 25: Tạo megaflow B-M2: post-CT new + commit + local output

```text
B-M2
match:
    recirc_id=0xB101
    ct_zone=2001
    ct_state=+trk+new
    outport=VM-B hoặc dependencies tương đương
    ...

actions:
    ct(commit,zone=2001)
    output:8
```

Kernel cài và execute B-M2:

```text
1. ct(commit,zone=2001)
2. tạo entry orig A:53172 -> B:80, reply B:80 -> A:53172
3. internal TCP state bắt đầu ở SYN_SENT vì zone 2001 mới thấy original SYN
4. output ofport 8 vào tap-B
```

### Bước 26: SYN đến TCP stack của VM-B

Web server đang listen port 80, nên guest TCP stack VM-B tạo SYN/ACK.

## 2.5. TCP SYN/ACK: VM-B -> VM-A

### Bước 27: SYN/ACK vào kernel chassisB

```text
10.0.0.20:80 -> 10.0.0.10:53172
TCP flags=SYN,ACK
in_port=tap-B
recirc_id=0
```

### Bước 28: Reverse-direction megaflow lookup trên chassisB: MISS

B-M1/B-M2 mô tả packet đến từ tunnel vào VM-B, không mô tả packet từ `tap-B` đi ra. Kernel upcall tới `ovs-vswitchd`.

### Bước 29: Packet match B-OF-07 trong physical table 0

```text
metadata=0x2a
reg14=0x12     # VM-B là logical inport
```

### Bước 30: Packet match B-OF-08 và lookup reply trong zone 2001

B-OF-08 gọi `ct(table=17,zone=2001)`. `ovs-vswitchd` tạo B-M3:

```text
B-M3
match:
    recirc_id=0
    in_port=tap-B
    TCP reverse tuple
    ...

actions:
    ct(zone=2001)
    recirc(0xB102)
```

Conntrack tìm thấy reply tuple và trả:

```text
ct_state=+trk+est+rpl
ct_zone=2001
```

Linux conntrack coi SYN/ACK là established direction sau khi thấy traffic hai chiều, dù entry còn dùng timeout ngắn cho đến ACK thứ ba.

### Bước 31: Post-CT reply miss rồi match B-OF-09

`recirc_id=0xB102` chưa có megaflow, nên kernel upcall. `ovs-vswitchd` tiếp tục table 17 và match B-OF-09 vì packet có `+trk+est+rpl`. Đây là automatic allow của stateful Security Group. Không cần SG-B egress rule riêng.

### Bước 32: Tạo B-M4: established reply + Geneve output

```text
B-M4
match:
    recirc_id=0xB102
    ct_zone=2001
    ct_state=+trk+est+rpl
    ...

actions:
    Geneve VNI=0x2a
    TLV inport=0x12 outport=0x11
    output:geneve-to-chassisA
```

## 2.6. SYN/ACK tới chassisA

### Bước 33: Tunnel receive trên chassisA: MISS

Packet reverse direction đến Geneve vport chassisA. Chưa có reverse tunnel megaflow nên upcall.

### Bước 34: Packet match A-OF-09 rồi lookup zone 1001

Physical table 0 nạp:

```text
metadata=0x2a
reg14=0x12
reg15=0x11
```

Logical egress pipeline tới VM-A gọi CT zone 1001. `ovs-vswitchd` tạo A-M3 pre-CT reverse.

### Bước 35: Conntrack A nhận diện established reply

```text
ct_state=+trk+est+rpl
ct_zone=1001
```

Post-CT lookup miss, upcall.

### Bước 36: Automatic ingress allow tại VM-A

Reply traffic của connection được SG-A egress `allow-related` commit trước đó tự động cho phép. Không cần SG-A ingress rule.

### Bước 37: Tạo A-M4 và output SYN/ACK vào VM-A

```text
A-M4
match:
    recirc_id=0xA102
    ct_zone=1001
    ct_state=+trk+est+rpl
    ...

actions:
    output:tap-A
```

VM-A nhận SYN/ACK.

## 2.7. ACK thứ ba hoàn tất TCP handshake

### Bước 38: VM-A gửi ACK

```text
10.0.0.10:53172 -> 10.0.0.20:80
TCP flags=ACK
```

### Bước 39: Pre-CT A-M1 HIT

Direction và relevant mask giống SYN, nên kernel chassisA chạy CT mà không upcall.

Conntrack trả:

```text
ct_state=+trk+est
```

### Bước 40: Post-CT established có thể MISS lần đầu

A-M2 match `+new`; ACK là `+est`. Kernel có thể miss ở `recirc_id=0xA101`, upcall và cài A-M5:

```text
A-M5
match: recirc_id=0xA101,ct_zone=1001,ct_state=+trk+est,...
actions: tunnel chassisB
```

### Bước 41: ChassisB pre-CT B-M1 HIT

Conntrack zone 2001 trả `+trk+est`. B-M2 ban đầu match `+new`, nên post-CT established path có thể miss một lần và tạo B-M5:

```text
B-M5
match: recirc_id=0xB101,ct_zone=2001,ct_state=+trk+est,...
actions: output tap-B
```

VM-B nhận ACK. TCP handshake hoàn tất.

## 2.8. HTTP request và response

### Bước 42: `curl` gửi HTTP request

Packet thường mang `PSH,ACK`:

```text
GET / HTTP/1.1
Host: 10.0.0.20
...
```

Direction A -> B:

```text
chassisA:
    A-M1 HIT -> ct zone 1001 -> +est -> A-M5 HIT -> Geneve

chassisB:
    B-M1 HIT -> ct zone 2001 -> +est -> B-M5 HIT -> tap-B
```

Không còn upcall trong minimal model.

### Bước 43: Web server trả HTTP 200

Response có thể được chia thành một hoặc nhiều TCP segments:

```text
HTTP/1.1 200 OK
Content-Length: 10

hello VM-A
```

Direction B -> A:

```text
chassisB:
    B-M3 HIT -> ct zone 2001 -> +est+rpl -> B-M4 HIT -> Geneve

chassisA:
    A-M3 HIT -> ct zone 1001 -> +est+rpl -> A-M4 HIT -> tap-A
```

`curl` đọc body và in:

```text
hello VM-A
```

### Bước 44: ACK cho data

ACK-only packets dùng cùng established megaflows nếu OpenFlow path không phụ thuộc TCP flags. Conntrack cập nhật sequence/window state và timeout cho session.

## 2.9. TCP teardown

Giả sử `curl` chủ động đóng connection.

### Bước 45: VM-A gửi FIN/ACK

```text
A -> B, flags=FIN,ACK
```

Nó vẫn match OVS `ct_state=+trk+est`. A-M1/A-M5 và B-M1/B-M5 tiếp tục được dùng trong minimal model. Conntrack zone 1001/2001 chuyển TCP internal state sang FIN-related state.

### Bước 46: VM-B ACK FIN và gửi FIN/ACK

Reply direction vẫn match `+trk+est+rpl`, dùng B-M3/B-M4 và A-M3/A-M4.

### Bước 47: VM-A gửi ACK cuối

Original direction tiếp tục match established path. Conntrack chuyển dần sang `TIME_WAIT` rồi xóa entry sau timeout.

### Bước 48: Megaflow và conntrack hết hạn độc lập

- Conntrack entry sống theo TCP timeout/state machine.
- Megaflow có lifecycle datapath cache riêng, có thể bị idle expiration hoặc revalidation khi OpenFlow thay đổi.
- Xóa conntrack entry không đồng nghĩa ngay lập tức xóa megaflow.

## 2.10. Timeline conntrack của toàn bộ TCP session

| Packet | ChassisA zone 1001 | ChassisB zone 2001 | Ý nghĩa |
|---|---|---|---|
| Trước SYN | Không có entry | Không có entry | Fresh-new |
| SYN trước commit | Packet `+trk+new`, chưa có persistent entry | Chưa thấy packet | Lookup chỉ phân loại |
| SYN sau A-M2 | Entry được tạo, internal state `SYN_SENT` | Chưa thấy packet | SG-A đã allow và commit |
| SYN sau B-M2 | Entry `SYN_SENT` | Entry `SYN_SENT` | SG-B đã allow và commit |
| SYN/ACK trên B | Chưa thay đổi | Packet `+trk+est+rpl`, internal state tiến tới handshake hai chiều | Reply tuple match |
| SYN/ACK trên A | Packet `+trk+est+rpl` | Entry đã thấy hai chiều | Automatic return allow |
| ACK thứ ba trên A | Packet `+trk+est`, internal state tiến tới `ESTABLISHED` | Chờ ACK | Original direction |
| ACK thứ ba trên B | Entry `ESTABLISHED` | Entry `ESTABLISHED` | TCP handshake hoàn tất |
| HTTP request PSH/ACK | `+trk+est` | `+trk+est` | Không tạo entry mới |
| HTTP response PSH/ACK | `+trk+est+rpl` | `+trk+est+rpl` | Reply direction |
| FIN từ A | `+trk+est`, internal state chuyển sang closing | `+trk+est` | FIN vẫn là established packet |
| FIN/ACK từ B | `+trk+est+rpl` | `+trk+est+rpl` | Closing reply |
| ACK cuối | Entry đi vào timeout đóng, thường TIME_WAIT ở một phía state machine | Tương tự | Sau timeout entry bị xóa |

`ct(commit)` không chạy lại để tạo một entry mới cho mỗi ACK hoặc PSH. Các packet sau chỉ lookup entry hiện có, cập nhật TCP state, counters và timeout.

## 2.11. Kết quả

```text
curl exit code: 0
stdout: hello VM-A
```

## 2.12. Principal megaflows

| Chassis | Flow | Vai trò |
|---|---|---|
| A | A-M1 | Original pre-CT |
| A | A-M2 | Original `+new`, commit/tunnel |
| A | A-M5 | Original `+est`, tunnel |
| A | A-M3 | Reverse pre-CT |
| A | A-M4 | Reverse `+est+rpl`, output VM-A |
| B | B-M1 | Request pre-CT vào VM-B |
| B | B-M2 | Request `+new`, commit/output |
| B | B-M5 | Request `+est`, output |
| B | B-M3 | Reply pre-CT từ VM-B |
| B | B-M4 | Reply `+est+rpl`, tunnel |

Số flow thật có thể nhiều hơn do fragment handling, conjunctions, TCP flag masks, tunnel masks, sampling hoặc revalidation.

## 2.13. Conntrack cuối handshake

```text
chassisA zone 1001:
    orig A:53172 -> B:80
    reply B:80 -> A:53172
    TCP ESTABLISHED

chassisB zone 2001:
    orig A:53172 -> B:80
    reply B:80 -> A:53172
    TCP ESTABLISHED
```

---

# 3. Kịch bản 2: VM-A stateful, VM-B stateless

## 3.1. Security Group setup

```text
SG-A: stateful=true
    egress TCP dst=10.0.0.20 dst_port=80

SG-B: stateful=false
    ingress TCP src=10.0.0.10 dst_port=80
```

Không có SG-B egress rule. Đây là nguyên nhân reply bị drop tại VM-B.

VM-A chạy:

```bash
curl --connect-timeout 5 http://10.0.0.20/
```

Giả sử source port là `53173`.

## 3.2. Trạng thái fresh-new và OpenFlow delta

Không có megaflow và conntrack entry cho tuple mới. ChassisA giữ stateful OpenFlow path giống A-OF-01 tới A-OF-08, nhưng dùng continuation riêng của scenario này:

```text
A2 original CT continuation = recirc_id 0xA201
A2 reply CT continuation    = recirc_id 0xA202
```

ChassisB không cài B-OF-02/B-OF-03/B-OF-05 cho packet ingress được `allow-stateless`. Thay vào đó có:

```text
B2-OF-01
table=0,in_port=6,tun_id=0x2a,OVN-outport=0x12
actions=load metadata/reg14/reg15,resubmit(,40)

B2-OF-02
table=41,priority=2100,reg15=0x12,
ip,nw_src=10.0.0.10,tcp,tp_dst=80
actions=resubmit(,64)

B2-OF-03
table=64,reg15=0x12
actions=output:8

B2-OF-04
table=17,priority=0,reg14=0x12
actions=drop
```

B2-OF-02 không gọi `ct()`. B2-OF-04 là default egress drop cho packet từ VM-B vì SG-B không có egress allow rule.

## 3.3. SYN từ VM-A tới chassisA

### Bước 1: VM-A tạo SYN

```text
10.0.0.10:53173 -> 10.0.0.20:80
flags=SYN
```

### Bước 2: Kernel chassisA megaflow MISS

Packet vào `tap-A`, kernel extract key và không tìm thấy flow. Upcall đến `ovs-vswitchd`.

### Bước 3: `ovs-vswitchd` match A-OF-01 rồi A-OF-02

A-OF-01 match `in_port=7`, nạp:

```text
metadata=0x2a
reg14=0x11
reg13[0..15]=1001
```

A-OF-01 `resubmit(,8)`. Packet match A-OF-02 vì source MAC/IP hợp lệ, rồi `resubmit(,16)`.

### Bước 4: Packet match A-OF-03 và gọi CT Zone 1001

A-OF-03 gọi `ct(table=17,zone=1001)`. Scenario 2 dùng continuation `recirc_id=0xA201`. `ovs-vswitchd` tạo A2-M1:

```text
match: recirc_id=0,in_port=tap-A,TCP dst=10.0.0.20:80,...
actions: ct(zone=1001),recirc(0xA201)
```

### Bước 5: Conntrack A trả `+trk+new`

Zone 1001 chưa có entry. Recirc lookup miss và upcall lần hai.

### Bước 6: Packet match A-OF-04 rồi A-OF-06

A-OF-04 match `+trk+new` và TCP destination port 80, nạp commit hint. A-OF-06 gọi `ct(commit,zone=1001)`. Conntrack entry trở thành:

```text
zone=1001
orig=10.0.0.10:53173 -> 10.0.0.20:80
reply=10.0.0.20:80 -> 10.0.0.10:53173
state=SYN_SENT
```

### Bước 7: Tạo A2-M2 và tunnel tới chassisB

```text
match: recirc_id=0xA201,ct_state=+trk+new,ct_zone=1001,...
actions: set Geneve VNI/TLV, output chassisB
```

## 3.4. SYN tới chassisB với stateless ingress SG

### Bước 8: Tunnel receive MISS trên chassisB

Kernel decap, không có megaflow, upcall.

### Bước 9: Packet match B2-OF-01

B2-OF-01 khôi phục `metadata=0x2a`, `reg14=0x11`, `reg15=0x12` rồi `resubmit(,40)`. Packet vào logical egress pipeline tới VM-B.

### Bước 10: Packet match B2-OF-02 và bypass CT

SG-B ingress rule được compile thành B2-OF-02. Packet match:

```text
outport=VM-B
src=10.0.0.10
tcp.dst=80
action=allow-stateless
```

Không gọi CT Zone 2001. Không có `recirc_id` do SG-B.

### Bước 11: Tạo B2-M1 direct-output

```text
B2-M1
match:
    recirc_id=0
    in_port=Geneve
    VNI/TLV của LS-WEB, VM-A -> VM-B
    TCP dst=80
    ...
actions:
    output:tap-B
```

SYN đến VM-B.

## 3.5. SYN/ACK bị drop khi rời VM-B

### Bước 12: VM-B tạo SYN/ACK

```text
10.0.0.20:80 -> 10.0.0.10:53173
flags=SYN,ACK
```

### Bước 13: Kernel chassisB reverse lookup MISS

Direction từ `tap-B` chưa có megaflow; upcall tới `ovs-vswitchd`.

### Bước 14: Physical table 0 nạp VM-B là logical inport

```text
metadata=0x2a
reg14=0x12
```

Port Security pass.

### Bước 15: SYN/ACK không match allow rule và rơi vào B2-OF-04

Vì SG-B stateless:

- Ingress `allow-stateless` trước đó không tạo conntrack entry.
- Không có automatic return permission.
- Egress pipeline không có rule allow.

Packet rơi vào default drop ACL.

### Bước 16: Tạo B2-M2 drop megaflow

```text
B2-M2
match:
    recirc_id=0
    in_port=tap-B
    ip_src=10.0.0.20
    ip_dst=10.0.0.10
    ip_proto=TCP
    ... mask đủ phân biệt policy ...
actions:
    drop
```

SYN/ACK không bao giờ đi vào Geneve.

## 3.6. Retransmission và cache hit

### Bước 17: VM-A không nhận SYN/ACK

Guest TCP stack chờ RTO rồi retransmit SYN cùng tuple.

### Bước 18: ChassisA A2-M1 HIT

Kernel không upcall:

```text
A2-M1 -> ct(zone=1001)
```

Conntrack vẫn coi connection chưa hoàn tất; SYN retransmission thường tiếp tục ở `+trk+new` path. A2-M2 HIT, packet lại tunnel tới chassisB.

### Bước 19: ChassisB B2-M1 HIT

SYN retransmission được output tới VM-B hoàn toàn trong kernel fast path.

### Bước 20: SYN/ACK retransmission B2-M2 HIT

VM-B gửi SYN/ACK; kernel chassisB match drop megaflow B2-M2 và drop ngay, không upcall.

### Bước 21: Chu kỳ lặp đến timeout

```text
VM-A SYN        -> A2-M1/A2-M2 hit -> Geneve
VM-B receives   -> B2-M1 hit
VM-B SYN/ACK    -> B2-M2 hit -> drop
```

Sau số lần retransmit do TCP stack quy định, `curl` hết `--connect-timeout`.

### Bước 22: Conntrack A hết hạn

Zone 1001 có entry unidirectional/SYN state. Vì không bao giờ thấy reply, entry hết hạn theo timeout ngắn của TCP handshake incomplete.

ChassisB không có conntrack entry cho session vì SG-B stateless chưa từng gọi `ct()`.

## 3.7. Timeline conntrack và drop point

| Thời điểm | ChassisA zone 1001 | ChassisB | Kết quả |
|---|---|---|---|
| SYN trước ACL | `+trk+new`, chưa commit | Không CT | A tiếp tục kiểm tra SG |
| SYN sau A2-M2 | Entry `SYN_SENT` đã commit | Không CT | SYN đi qua Geneve |
| SYN vào VM-B | Entry A vẫn `SYN_SENT` | Stateless path, không tạo zone 2001 entry | VM-B nhận SYN |
| SYN/ACK rời VM-B | ChassisA chưa thấy reply | Không match egress allow, B2-OF-04 drop | Reply không vào tunnel |
| SYN retransmission | Vẫn `+trk+new`, refresh timeout ngắn | B2-M1 direct output | Lặp lại |
| Timeout | Entry A bị xóa sau incomplete-handshake timeout | Không có entry để xóa | curl timeout |

## 3.8. Kết quả

```text
curl: connection timed out
không nhận được "hello VM-A"
```

## 3.9. Điểm cốt lõi

```text
VM-A stateful:
    SYN được commit trong zone A

VM-B stateless:
    ingress allow chỉ cho phép SYN hiện tại
    không tạo quyền egress cho SYN/ACK

Không có SG-B egress rule:
    SYN/ACK bị drop trước Geneve
```

Nếu SG-B vẫn có default `egress any-any`, kết quả sẽ khác: SYN/ACK có thể rời VM-B và SG-A stateful có thể cho phép reply vào VM-A.

---

# 4. Kịch bản 3: VM-A stateless, VM-B stateful

## 4.1. Security Group setup

```text
SG-A: stateful=false
    egress TCP dst=10.0.0.20 dst_port=80

SG-B: stateful=true
    ingress TCP src=10.0.0.10 dst_port=80
```

Không có SG-A ingress rule. VM-B stateful có thể tự động cho phép SYN/ACK rời VM-B, nhưng VM-A stateless không có state để tự động cho phép SYN/ACK đi vào.

Giả sử source port là `53174`.

## 4.2. Trạng thái fresh-new và OpenFlow delta

```text
không có megaflow liên quan tuple mới
không có conntrack entry trên hai chassis
```

ChassisA stateless dùng:

```text
A3-OF-01 table=0  local tap-A -> metadata/reg14 -> table 8
A3-OF-02 table=8  Port Security pass -> table 17
A3-OF-03 table=17 TCP dst 80 allow-stateless -> table 19
A3-OF-04 table=19 MAC-B -> reg15=0x12 -> table 32
A3-OF-05 table=32 Geneve output ofport 5
A3-OF-06 table=41 default ingress-to-VM-A drop
```

Không rule nào trong A3-OF-01 tới A3-OF-05 gọi `ct()` hoặc `ct(commit)`. ChassisB vẫn dùng stateful rules B-OF-01 tới B-OF-09, nhưng continuation của scenario 3 là `0xB301` cho request và `0xB302` cho reply.

## 4.3. SYN rời VM-A không qua conntrack

### Bước 1: VM-A tạo SYN

```text
10.0.0.10:53174 -> 10.0.0.20:80
flags=SYN
```

### Bước 2: Kernel chassisA megaflow MISS

Upcall tới `ovs-vswitchd`.

### Bước 3: Packet match A3-OF-01 rồi A3-OF-02

A3-OF-01 nạp `metadata=0x2a`, `reg14=0x11` và resubmit table 8. A3-OF-02 xác nhận MAC/IP source hợp lệ rồi resubmit table 17.

### Bước 4: Packet match A3-OF-03 `allow-stateless`

A3-OF-03 match TCP/80 và resubmit thẳng tới L2 lookup. Packet bypass conntrack:

```text
không CT Zone 1001
không ct_state=+new
không commit
không recirc_id do ACL
```

### Bước 5: Packet match A3-OF-04 và chọn VM-B

```text
reg15=0x12
```

A3-OF-04 resubmit table 32 và packet match A3-OF-05.

### Bước 6: Tạo A3-M1 direct tunnel megaflow

```text
A3-M1
match:
    recirc_id=0
    in_port=tap-A
    ip_src=10.0.0.10
    ip_dst=10.0.0.20
    TCP dst=80
    ...
actions:
    Geneve VNI/TLV
    output:chassisB
```

SYN rời chassisA mà không có conntrack entry trên A.

## 4.4. SYN tới VM-B và được stateful SG commit

### Bước 7: Tunnel receive MISS trên chassisB

Kernel decap, upcall.

### Bước 8: Packet match B-OF-01 và khôi phục logical context

```text
metadata=0x2a
reg14=0x11
reg15=0x12
```

### Bước 9: Packet match B-OF-02 và gọi CT Zone 2001

Scenario 3 dùng continuation `recirc_id=0xB301`. Tạo B3-M1:

```text
match: recirc_id=0,tunnel packet A->B,TCP dst=80,...
actions: ct(zone=2001),recirc(0xB301)
```

### Bước 10: Conntrack B trả `+trk+new`

Post-CT lookup miss, upcall.

### Bước 11: Packet match B-OF-03 rồi B-OF-05

B-OF-03 allow packet mới và nạp commit hint. B-OF-05 gọi `ct(commit,zone=2001)`.

```text
zone=2001
orig=10.0.0.10:53174 -> 10.0.0.20:80
reply=10.0.0.20:80 -> 10.0.0.10:53174
state=handshake initial
```

### Bước 12: Tạo B3-M2 với commit và output SYN tới tap-B

```text
B3-M2 actions:
    ct(commit,zone=2001)
    output:8
```

VM-B nhận SYN.

## 4.5. SYN/ACK được VM-B stateful tự động cho phép rời đi

### Bước 13: VM-B tạo SYN/ACK

```text
10.0.0.20:80 -> 10.0.0.10:53174
flags=SYN,ACK
```

### Bước 14: Reverse megaflow MISS trên chassisB

Upcall, nạp `metadata=0x2a`, `reg14=0x12`.

### Bước 15: Packet match B-OF-08 và lookup zone 2001

Tạo B3-M3 pre-CT reverse. Conntrack tìm reply tuple:

```text
ct_state=+trk+est+rpl
```

### Bước 16: Packet `+trk+est+rpl` match B-OF-09

Dù SG-B không có egress rule, reply của connection đã được ingress `allow-related` commit được tự động cho phép.

### Bước 17: Tạo B3-M4 và tunnel SYN/ACK tới chassisA

```text
match: recirc_id=0xB302,ct_zone=2001,ct_state=+trk+est+rpl,...
actions: Geneve to chassisA
```

## 4.6. SYN/ACK bị SG-A stateless drop tại chassisA

### Bước 18: Reverse tunnel receive MISS trên chassisA

Kernel decap, upcall.

### Bước 19: Physical tunnel rule khôi phục logical egress context tới VM-A

```text
metadata=0x2a
reg14=0x12
reg15=0x11
```

### Bước 20: Không có conntrack lookup cho SG-A

SG-A là stateless. SYN trước đó không tạo entry trong zone 1001. Packet reply không có automatic return permission.

### Bước 21: SYN/ACK match A3-OF-06 default drop

SYN/ACK đi theo `to-lport` VM-A nhưng chỉ có SG-A egress rule. Nó không match A3-OF-03 vì direction và logical port khác, nên rơi vào A3-OF-06 default drop.

### Bước 22: Tạo A3-M2 drop megaflow

```text
A3-M2
match:
    recirc_id=0
    in_port=Geneve
    ip_src=10.0.0.20
    ip_dst=10.0.0.10
    TCP reply tuple/mask
    ...
actions:
    drop
```

SYN/ACK không đến VM-A.

## 4.7. Retransmission

### Bước 23: VM-A retransmit SYN

A3-M1 HIT, packet tunnel trực tiếp, không conntrack trên A.

### Bước 24: ChassisB xử lý SYN retransmission

B3-M1 HIT -> conntrack zone 2001. Vì B đã thấy SYN/ACK reply direction, internal conntrack state có thể đã lên established với timeout ngắn; packet original direction tiếp tục được stateful policy cho phép. B3 post-CT flow tương ứng HIT hoặc tạo thêm established megaflow một lần.

### Bước 25: VM-B retransmit SYN/ACK

B3 reverse flows HIT; packet tunnel về A.

### Bước 26: ChassisA A3-M2 HIT và drop

Không upcall. Chu kỳ lặp đến `curl` timeout.

### Bước 27: Conntrack B hết hạn

B có entry đã thấy traffic hai chiều ở mức packet path của B, nhưng không bao giờ nhận ACK thứ ba từ A. Conntrack giữ timeout ngắn rồi xóa entry.

A không có conntrack entry cho session.

## 4.8. Timeline conntrack và drop point

| Thời điểm | ChassisA | ChassisB zone 2001 | Kết quả |
|---|---|---|---|
| SYN rời VM-A | Stateless, không CT entry | Chưa thấy packet | Tunnel trực tiếp |
| SYN vào VM-B | Không entry | `+trk+new`, B3-M2 commit `SYN_SENT` | VM-B nhận SYN |
| SYN/ACK rời VM-B | Không entry | `+trk+est+rpl`, automatic allow | Reply đi qua Geneve |
| SYN/ACK tới A | A3-OF-06 default drop, không CT lookup | Entry B đã thấy hai chiều | VM-A không nhận reply |
| SYN retransmission | Stateless direct tunnel | Entry B tiếp tục theo dõi incomplete handshake | Lặp lại |
| Timeout | Không có entry | Entry B hết hạn vì không thấy ACK thứ ba | curl timeout |

## 4.9. Kết quả

```text
VM-B thực sự đã phát SYN/ACK
Geneve đã mang SYN/ACK về chassisA
SG-A stateless drop trước tap-A
curl timeout
```

Điểm khác kịch bản 2:

```text
Kịch bản 2: drop tại chassisB trước tunnel reply
Kịch bản 3: reply qua tunnel thành công, drop tại chassisA
```

---

# 5. Kịch bản 4: ICMP 4 gói, cả hai Security Group stateful

## 5.1. Security Group setup

```text
SG-A: stateful=true
    egress ICMP dst=10.0.0.20

SG-B: stateful=true
    ingress ICMP src=10.0.0.10
```

Không có reverse rule thủ công.

VM-A chạy:

```bash
ping -c 4 10.0.0.20
```

Giả sử tiến trình `ping` dùng ICMP identifier `0x4242`. Bốn Echo Request có sequence `1,2,3,4`.

Conntrack ICMP tuple gồm IP addresses, protocol, ICMP identifier, type và code; sequence number không nằm trong conntrack tuple. Vì vậy bốn request của cùng tiến trình thường dùng chung một conntrack entry.

## 5.2. Fresh-new state và OpenFlow ICMP

```text
chassisA zone 1001: không có ICMP entry id=0x4242
chassisB zone 2001: không có ICMP entry id=0x4242
không có megaflow cho ICMP A tới B
```

OpenFlow stateful path giống TCP về cấu trúc, nhưng ACL match ICMP:

```text
IA-OF-01 table=16,ct_state=-trk,icmp -> ct(table=17,zone=1001)
IA-OF-02 table=17,+trk+new,icmp,icmp_type=8,nw_dst=10.0.0.20
         -> commit hint -> table 18
IA-OF-03 table=18 -> ct(commit,zone=1001) -> L2/tunnel
IA-OF-04 table=17,+trk+est -> automatic established allow

IB-OF-01 table=40,ct_state=-trk,icmp -> ct(table=41,zone=2001)
IB-OF-02 table=41,+trk+new,icmp,icmp_type=8,nw_src=10.0.0.10
         -> commit hint -> table 42
IB-OF-03 table=42 -> ct(commit,zone=2001) -> output tap-B
IB-OF-04 +trk+est+rpl -> automatic reply allow
```

Continuation cụ thể:

```text
chassisA request = 0xA401
chassisA reply   = 0xA402
chassisB request = 0xB401
chassisB reply   = 0xB402
```

## 5.3. Echo Request #1

### Bước 1: Guest VM-A tạo Echo Request seq=1

```text
src=10.0.0.10
dst=10.0.0.20
ICMP type=8 code=0 id=0x4242 seq=1
```

### Bước 2: Kernel chassisA megaflow MISS

Packet vào `tap-A`; kernel extract key gồm ICMP type/code và các fields khác. Không có flow, upcall.

### Bước 3: Packet match physical rule A-OF-01 và Port Security A-OF-02

```text
metadata=0x2a
reg14=0x11
```

Port Security pass.

### Bước 4: Packet match IA-OF-01 và gọi CT Zone 1001

`ovs-vswitchd` cấp `recirc_id=0xA401` và tạo megaflow IA-M1:

```text
match: recirc_id=0,in_port=tap-A,ICMP Echo Request dst=10.0.0.20,...
actions: ct(zone=1001),recirc(0xA401)
```

### Bước 5: Conntrack A trả `+trk+new`

Không có ICMP entry id `0x4242`:

```text
ct_state=+trk+new
```

Post-CT miss, upcall.

### Bước 6: Packet match IA-OF-02 rồi IA-OF-03

IA-OF-02 allow Echo Request mới và nạp commit hint. IA-OF-03 gọi `ct(commit,zone=1001)`. Conntrack entry A:

```text
zone=1001
orig: ICMP Echo Request 10.0.0.10 -> 10.0.0.20 id=0x4242
reply: ICMP Echo Reply 10.0.0.20 -> 10.0.0.10 id=0x4242
```

### Bước 7: Tạo IA-M2 và tunnel request tới chassisB

```text
match: recirc_id=0xA401,ct_state=+trk+new,ct_zone=1001,...
actions: set Geneve VNI/TLV, output chassisB
```

### Bước 8: ChassisB tunnel receive MISS

Decap, upcall, khôi phục:

```text
metadata=0x2a
reg14=0x11
reg15=0x12
```

### Bước 9: Packet match IB-OF-01 và gọi CT Zone 2001

Tạo IB-M1 pre-CT. Conntrack B trả `+trk+new`.

### Bước 10: Packet match IB-OF-02 rồi IB-OF-03

IB-OF-02 allow request mới. IB-OF-03 gọi `ct(commit,zone=2001)` và tạo entry cùng logical ICMP conversation trong zone 2001.

### Bước 11: Tạo IB-M2 với commit và output request tới VM-B

```text
IB-M2 actions:
    ct(commit,zone=2001)
    output:8
```

VM-B nhận Echo Request seq=1.

## 5.4. Echo Reply #1

### Bước 12: VM-B tạo Echo Reply seq=1

```text
src=10.0.0.20
dst=10.0.0.10
ICMP type=0 code=0 id=0x4242 seq=1
```

### Bước 13: Kernel chassisB reverse megaflow MISS

Packet từ `tap-B`; upcall.

### Bước 14: CT lookup zone 2001

Tạo IB-M3 pre-CT reverse. Conntrack tìm reply tuple:

```text
ct_state=+trk+est+rpl
```

### Bước 15: Automatic allow-related tại VM-B

Không cần SG-B egress ICMP rule. Tạo IB-M4 post-CT reply và tunnel tới A.

### Bước 16: ChassisA reverse tunnel MISS

Upcall; logical egress pipeline tới VM-A gọi CT zone 1001.

### Bước 17: Conntrack A trả `+trk+est+rpl`

Automatic reply allow của SG-A egress stateful. Tạo IA-M3 pre-CT reverse và IA-M4 post-CT output.

### Bước 18: VM-A nhận Echo Reply seq=1

`ping` in dòng đầu tiên.

## 5.5. Echo Request #2

### Bước 19: VM-A tạo seq=2

Cùng IP, ICMP ID và type; chỉ sequence thay đổi.

### Bước 20: IA-M1 pre-CT HIT

Megaflow mask thường không cần ICMP sequence vì SG không match sequence và conntrack tuple không dùng sequence.

Conntrack zone 1001 giờ trả:

```text
ct_state=+trk+est
```

### Bước 21: Post-CT original established có thể MISS lần đầu

IA-M2 ban đầu match `+new`. Request #2 là `+est`, nên kernel có thể upcall và cài IA-M5:

```text
match: recirc_id=0xA401,ct_zone=1001,ct_state=+trk+est,...
actions: Geneve chassisB
```

### Bước 22: ChassisB IB-M1 HIT, CT B trả `+est`

IB-M2 `+new` có thể không match; cài IB-M5 established-output một lần. VM-B nhận request #2.

### Bước 23: Reply #2 dùng reverse established cache

```text
chassisB: IB-M3 -> CT +est+rpl -> IB-M4 -> Geneve
chassisA: IA-M3 -> CT +est+rpl -> IA-M4 -> tap-A
```

Không upcall trong minimal model.

## 5.6. Echo Request/Reply #3 và #4

### Bước 24: Request #3

```text
IA-M1 HIT -> CT +est -> IA-M5 HIT
IB-M1 HIT -> CT +est -> IB-M5 HIT
```

### Bước 25: Reply #3

```text
IB-M3 HIT -> CT +est+rpl -> IB-M4 HIT
IA-M3 HIT -> CT +est+rpl -> IA-M4 HIT
```

### Bước 26: Request #4

Cùng fast path như request #3.

### Bước 27: Reply #4

Cùng fast path như reply #3.

### Bước 28: `ping` kết thúc

```text
4 packets transmitted
4 received
0% packet loss
```

### Bước 29: Conntrack ICMP timeout

Sau khi không còn packet, hai ICMP entries hết hạn theo ICMP conntrack timeout. Megaflows có cache lifecycle độc lập.

## 5.7. Timeline conntrack cho bốn Echo Request

| Packet | Zone 1001 trên A | Zone 2001 trên B | Megaflow behavior |
|---|---|---|---|
| Request seq 1 trước commit | `+trk+new` | Chưa thấy | Pre-CT miss, post-CT miss |
| Request seq 1 sau commit | Entry ICMP được tạo | Entry ICMP được tạo khi tới B | IA-M2 và IB-M2 được cài |
| Reply seq 1 | `+trk+est+rpl` | `+trk+est+rpl` | Reverse pre/post-CT flows được cài |
| Request seq 2 | `+trk+est` | `+trk+est` | Có thể miss một lần để cài established flow |
| Reply seq 2 | `+trk+est+rpl` | `+trk+est+rpl` | Reverse cache hit |
| Request/Reply seq 3 | `+est` và `+est+rpl` | `+est` và `+est+rpl` | Cache hit |
| Request/Reply seq 4 | `+est` và `+est+rpl` | `+est` và `+est+rpl` | Cache hit |
| Sau ping | Entry chờ ICMP timeout | Entry chờ ICMP timeout | Megaflow lifecycle độc lập |

## 5.8. Vì sao chỉ một ICMP conntrack entry cho bốn gói?

Conntrack key minh họa:

```text
zone
IPv4 src/dst
protocol=ICMP
icmp id=0x4242
icmp type/code
```

ICMP sequence `1..4` không tạo bốn keys khác nhau. Nó là dữ liệu giao thức dùng bởi `ping` để ghép từng reply với từng request, nhưng không phải field phân vùng conntrack entry trong trường hợp này.

## 5.9. Principal megaflows

| Chassis | Flow | Vai trò |
|---|---|---|
| A | IA-M1 | Request pre-CT |
| A | IA-M2 | Request #1 `+new` |
| A | IA-M5 | Request #2-#4 `+est` |
| A | IA-M3 | Reply pre-CT |
| A | IA-M4 | Reply `+est+rpl` |
| B | IB-M1 | Request pre-CT |
| B | IB-M2 | Request #1 `+new` |
| B | IB-M5 | Request #2-#4 `+est` |
| B | IB-M3 | Reply pre-CT |
| B | IB-M4 | Reply `+est+rpl` |

---

# 6. Kịch bản 5: VM-A stateful, VM-B stateless, ICMP 4 gói

## 6.1. Security Group setup

```text
SG-A: stateful=true
    egress ICMP dst=10.0.0.20

SG-B: stateful=false
    ingress ICMP src=10.0.0.10
```

Không có SG-B egress ICMP rule. Do đó Echo Request đi vào VM-B được allow, nhưng Echo Reply rời VM-B bị drop.

VM-A chạy:

```bash
ping -c 4 -W 1 10.0.0.20
```

Giả sử ICMP identifier `0x4343`.

## 6.2. Fresh-new state và OpenFlow ICMP mixed mode

```text
không có megaflow A/B cho ICMP id=0x4343
không có conntrack entry zone 1001 hoặc 2001
```

ChassisA dùng stateful ICMP flow với continuation `0xA501` và `0xA502`. ChassisB dùng stateless ingress và default egress drop:

```text
I5B-OF-01 table=41,reg15=0x12,icmp,icmp_type=8,nw_src=10.0.0.10
actions=resubmit(,64)

I5B-OF-02 table=64,reg15=0x12
actions=output:8

I5B-OF-03 table=17,reg14=0x12,icmp,priority=0
actions=drop
```

I5B-OF-01 không gọi conntrack. I5B-OF-03 drop Echo Reply khi nó bắt đầu từ tap-B.

## 6.3. Echo Request #1

### Bước 1: VM-A tạo request

```text
ICMP type=8 code=0 id=0x4343 seq=1
10.0.0.10 -> 10.0.0.20
```

### Bước 2: Kernel chassisA megaflow MISS

Upcall đến `ovs-vswitchd`.

### Bước 3: Packet match A-OF-01 và Port Security A-OF-02

```text
metadata=0x2a
reg14=0x11
```

### Bước 4: Packet match stateful IA-OF-01 và gọi CT Zone 1001

Scenario 5 dùng `recirc_id=0xA501`. Tạo I5A-M1 pre-CT:

```text
actions: ct(zone=1001),recirc(0xA501)
```

### Bước 5: Conntrack A trả `+trk+new`

Post-CT miss và upcall.

### Bước 6: Packet match IA-OF-02 rồi IA-OF-03

IA-OF-02 allow request mới. IA-OF-03 gọi `ct(commit,zone=1001)`.

```text
zone=1001
orig Echo Request A->B id=0x4343
reply Echo Reply B->A id=0x4343
```

### Bước 7: Tạo I5A-M2 và tunnel tới B

Request rời chassisA.

## 6.4. Echo Request #1 vào VM-B không qua conntrack

### Bước 8: Tunnel receive MISS trên chassisB

Decap và upcall.

### Bước 9: Logical egress pipeline tới VM-B

```text
metadata=0x2a
reg14=0x11
reg15=0x12
```

### Bước 10: Packet match I5B-OF-01 stateless ingress

```text
outport=VM-B
ICMP src=10.0.0.10
action=allow-stateless
```

Không CT zone 2001, không recirculation.

### Bước 11: Tạo I5B-M1 direct output

```text
match: tunnel A->B,ICMP Echo Request,...
actions: output tap-B
```

VM-B nhận request seq=1.

## 6.5. Echo Reply #1 bị drop tại chassisB

### Bước 12: VM-B tạo Echo Reply

```text
ICMP type=0 code=0 id=0x4343 seq=1
10.0.0.20 -> 10.0.0.10
```

### Bước 13: Reverse megaflow MISS

Packet từ `tap-B`; upcall.

### Bước 14: Không có automatic return state tại B

SG-B ingress `allow-stateless` không tạo conntrack entry. Không có SG-B egress rule.

### Bước 15: Echo Reply match I5B-OF-03 default egress drop

Echo Reply bị drop trong logical ingress/from-lport policy của VM-B trước khi L2 output qua Geneve hoàn tất.

### Bước 16: Tạo I5B-M2 drop megaflow

```text
match:
    recirc_id=0
    in_port=tap-B
    ICMP Echo Reply B->A
    ...
actions:
    drop
```

VM-A không nhận reply #1.

## 6.6. Echo Requests #2, #3, #4

### Bước 17: Request #2 trên chassisA

Cùng ICMP ID, sequence=2.

I5A-M1 HIT. Vì chưa từng thấy reply trong zone 1001, conntrack thường tiếp tục phân loại original ICMP traffic là `+trk+new`. I5A-M2 HIT và request đi qua tunnel.

### Bước 18: Request #2 trên chassisB

I5B-M1 HIT, output tới VM-B. Không CT.

### Bước 19: Reply #2

I5B-M2 HIT và drop trong kernel, không upcall.

### Bước 20: Request #3

```text
chassisA: I5A-M1 HIT -> CT zone 1001 -> I5A-M2 HIT -> Geneve
chassisB: I5B-M1 HIT -> tap-B
```

### Bước 21: Reply #3

```text
chassisB: I5B-M2 HIT -> drop
```

### Bước 22: Request #4

Cùng fast path như request #3.

### Bước 23: Reply #4

Cùng drop fast path.

### Bước 24: `ping` kết thúc

```text
4 packets transmitted
0 received
100% packet loss
```

### Bước 25: Conntrack cleanup

ChassisA có một ICMP entry chưa thấy reply; entry hết hạn sau timeout.

ChassisB không có conntrack entry cho traffic này vì stateless ACL không gọi CT.

## 6.7. Timeline conntrack và drop point

| Packet | ChassisA zone 1001 | ChassisB | Kết quả |
|---|---|---|---|
| Request seq 1 | `+trk+new`, commit một ICMP entry | Stateless, không CT | VM-B nhận request |
| Reply seq 1 | A chưa thấy reply | I5B-OF-03 drop trước Geneve | VM-A timeout seq 1 |
| Request seq 2 | Do chưa thấy reply, original traffic thường tiếp tục ở new/unreplied state | I5B-OF-01 hit | VM-B nhận request |
| Reply seq 2 | A vẫn chưa thấy reply | Drop megaflow hit | VM-A timeout seq 2 |
| Seq 3 và 4 | Cùng entry A được refresh | B không có entry | Tất cả reply bị drop |
| Sau ping | Entry A hết hạn theo ICMP unreplied timeout | Không có entry | 100% packet loss |

## 6.8. Kết quả và điều kiện đảo ngược kết quả

Kết quả trong setup đã định nghĩa:

```text
Echo Requests đến được VM-B
Echo Replies được VM-B tạo ra
SG-B egress default drop các replies
```

Nếu SG-B có thêm:

```text
egress ICMP dst=10.0.0.10
```

thì Echo Reply có thể rời VM-B. Khi tới chassisA, SG-A stateful sẽ lookup zone 1001, nhận `+trk+est+rpl` và tự động cho phép reply vào VM-A. Khi đó ping có thể thành công dù SG-B là stateless.

---

# 7. Bảng tổng kết năm kịch bản

| Kịch bản | CT trên A | CT trên B | Điểm drop | Kết quả |
|---|---:|---:|---|---|
| 1. TCP cả hai stateful | Có | Có | Không | `hello VM-A` |
| 2. TCP A stateful, B stateless | Có | Không | B egress SYN/ACK | curl timeout |
| 3. TCP A stateless, B stateful | Không | Có | A ingress SYN/ACK | curl timeout |
| 4. ICMP cả hai stateful | Có | Có | Không | 4/4 replies |
| 5. ICMP A stateful, B stateless | Có | Không | B egress Echo Reply | 0/4 replies |

Điểm cần nhớ:

```text
stateful không có nghĩa packet chỉ đi qua conntrack một lần trên toàn cloud.
Mỗi logical port/chassis có CT context riêng.

stateless không có nghĩa OVS không có kernel cache.
Stateless traffic vẫn dùng megaflow và fast path; nó chỉ bypass conntrack cho ACL đó.

cache hit không có nghĩa bỏ qua conntrack.
Nếu datapath actions chứa ct(), kernel vẫn chạy conntrack cho từng packet,
nhưng không cần upcall đến ovs-vswitchd.
```

---

# 8. Các lệnh kiểm chứng trong môi trường Kolla-Ansible

## 8.1. Xác minh Security Group stateful/stateless

```bash
openstack security group show <SG-ID> -f yaml
openstack security group rule list <SG-ID>
```

## 8.2. Xem Neutron đã tạo OVN NB ACL gì

Trên container NB DB:

```bash
docker exec -u0 ovn_nb_db \
  ovn-nbctl --columns=_uuid,direction,priority,match,action,external_ids \
  list ACL
```

Tìm:

```text
stateful=true  -> action=allow-related
stateful=false -> action=allow-stateless
```

## 8.3. Xem Logical_Flow theo datapath

```bash
docker exec -u0 ovn_sb_db \
  ovn-sbctl --no-leader-only lflow-list <DATAPATH-UUID>
```

Tập trung stage:

```text
ls_in_pre_acl
ls_in_pre_stateful
ls_in_acl
ls_in_stateful
ls_in_l2_lkup
ls_out_pre_acl
ls_out_pre_stateful
ls_out_acl
ls_out_stateful
```

## 8.4. Xem Datapath_Binding và Port_Binding keys

```bash
docker exec -u0 ovn_sb_db \
  ovn-sbctl --no-leader-only \
  --columns=_uuid,tunnel_key,external_ids \
  list Datapath_Binding
```

```bash
docker exec -u0 ovn_sb_db \
  ovn-sbctl --no-leader-only \
  --columns=logical_port,datapath,tunnel_key,chassis,mac \
  find Port_Binding logical_port=<LPORT-UUID>
```

## 8.5. Xem OpenFlow do ovn-controller cài

```bash
docker exec -u0 openvswitch_vswitchd \
  ovs-ofctl -O OpenFlow13 --names dump-flows br-int
```

Lọc conntrack:

```bash
docker exec -u0 openvswitch_vswitchd \
  ovs-ofctl -O OpenFlow13 --names dump-flows br-int | \
  grep -E 'ct_state|ct_mark|ct_label|actions=.*ct\('
```

## 8.6. Xem datapath megaflow và masks

```bash
docker exec -u0 openvswitch_vswitchd \
  ovs-appctl dpctl/dump-flows -m
```

Lọc theo IP:

```bash
docker exec -u0 openvswitch_vswitchd \
  ovs-appctl dpctl/dump-flows -m | \
  grep -E '10\.0\.0\.10|10\.0\.0\.20|recirc_id|ct_state|ct_zone'
```

`value/mask` cần đọc đúng:

```text
ct_zone(0/0)
    field bị wildcard hoàn toàn, không phải zone thực tế bằng 0

ct_zone(1001/0xffff)
    exact match zone 1001
```

## 8.7. Xem cache hit/miss và số masks

```bash
docker exec -u0 openvswitch_vswitchd \
  ovs-appctl dpctl/show -s
```

Theo dõi các counter:

```text
lookups: hit missed lost
flows
masks: hit total hit/pkt
```

## 8.8. Xem conntrack entries theo zone

```bash
docker exec -u0 openvswitch_vswitchd \
  ovs-appctl dpctl/dump-conntrack zone=1001
```

```bash
docker exec -u0 openvswitch_vswitchd \
  ovs-appctl dpctl/dump-conntrack zone=2001
```

## 8.9. Xem CT Zone mappings do ovn-controller cấp

```bash
docker exec -u0 openvswitch_db \
  ovs-vsctl get Bridge br-int external_ids | \
  tr ',' '\n' | grep 'ct-zone'
```

## 8.10. Trace logical pipeline

```bash
docker exec -u0 ovn_controller \
  ovn-trace <LOGICAL-SWITCH-NAME> \
  'inport == "<LPORT-A>" && eth.src == <MAC-A> && eth.dst == <MAC-B> && ip4.src == 10.0.0.10 && ip4.dst == 10.0.0.20 && tcp.src == 53172 && tcp.dst == 80'
```

Với stateful path, truyền CT state phù hợp bằng các option của `ovn-trace` để mô phỏng `new`, `est`, `rpl`.

## 8.11. Trace OpenFlow translation

```bash
docker exec -u0 openvswitch_vswitchd \
  ovs-appctl ofproto/trace br-int \
  'in_port=<OFPORT-A>,eth_src=<MAC-A>,eth_dst=<MAC-B>,tcp,nw_src=10.0.0.10,nw_dst=10.0.0.20,tp_src=53172,tp_dst=80,tcp_flags=2' \
  -generate
```

`ofproto/trace` có thể hiển thị:

```text
OpenFlow tables/rules đã đi qua
Final flow
Megaflow mask dự kiến
Datapath actions
```

## 8.12. Quan sát Geneve

```bash
tcpdump -ni <tunnel-interface> \
  'udp port 6081 and host <REMOTE-ENCAP-IP>'
```

```bash
tcpdump -ni genev_sys_6081 -e -vv
```

## 8.13. Quan sát packet ở tap hai đầu

```bash
tcpdump -ni tap-A 'host 10.0.0.20 and tcp port 80'
tcpdump -ni tap-B 'host 10.0.0.10 and tcp port 80'
```

ICMP:

```bash
tcpdump -ni tap-A 'icmp and host 10.0.0.20'
tcpdump -ni tap-B 'icmp and host 10.0.0.10'
```

---

# 9. Nguồn chính thức

1. OVN Northbound database ACL semantics: `allow-related`, `allow-stateless`, directions and return traffic behavior.  
   https://www.ovn.org/support/dist-docs/ovn-nb.5.html

2. OVN logical flow pipeline, pre-ACL, pre-stateful, ACL evaluation and stateful stages.  
   https://docs.ovn.org/en/latest/ref/ovn-logical-flows.7.html

3. OVN architecture: Datapath_Binding, Port_Binding, OpenFlow metadata and Geneve tunnel metadata.  
   https://www.ovn.org/support/dist-docs/ovn-architecture.7.html

4. OVN Southbound database schema: Datapath_Binding, Port_Binding and Logical_Flow.  
   https://www.ovn.org/support/dist-docs/ovn-sb.5.html

5. Neutron ML2/OVN mapping: stateful Security Group -> `allow-related`, stateless Security Group -> `allow-stateless`.  
   https://opendev.org/openstack/neutron/commit/87f7abb86cad13c8bc04b4e6165600ee6fd9ef7c

6. Linux OVS datapath: extract key, flow lookup, execute actions or queue packet to userspace on miss.  
   https://docs.kernel.org/networking/openvswitch.html

7. OVS datapath wildcard key/mask format.  
   https://docs.openvswitch.org/en/stable/topics/datapath/

8. OVS megaflow cache, wildcard masks and fields required to exclude higher-priority OpenFlow rules.  
   https://docs.openvswitch.org/en/stable/tutorials/faucet/

9. OVS conntrack tutorial: SYN, SYN/ACK, ACK, data, FIN and conntrack state transitions.  
   https://docs.openvswitch.org/en/stable/tutorials/ovs-conntrack/

10. OVS `ct()` and `resubmit` action semantics.  
    https://docs.openvswitch.org/en/latest/ref/ovs-actions.7/

11. Linux conntrack Netlink schema, including ICMP identifier/type/code tuple fields.  
    https://docs.kernel.org/next/netlink/specs/conntrack.html
