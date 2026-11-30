// shortframe: what root inside a computer can do that AF_PACKET refuses (it will not send a frame
// shorter than an Ethernet header): hand the network card frames of any length, 0 included.
// insmod shortframe.ko dev=eth0 len=4 fill=VFKT count=1   (the module sends, then refuses to stay)
#include <linux/module.h>
#include <linux/netdevice.h>
#include <linux/skbuff.h>
#include <linux/string.h>

static char *dev = "eth0";
static int len = 4;
static char *fill = "VFKT";
static int count = 1;
module_param(dev, charp, 0);
module_param(len, int, 0);
module_param(fill, charp, 0);
module_param(count, int, 0);

static int __init shortframe_init(void)
{
	struct net_device *nd = dev_get_by_name(&init_net, dev);
	int i, sent = 0;

	if (!nd)
		return -ENODEV;
	for (i = 0; i < count; i++) {
		struct sk_buff *skb = alloc_skb(len + LL_RESERVED_SPACE(nd) + 16, GFP_KERNEL);
		u8 *p;
		size_t fl = strlen(fill);

		if (!skb)
			break;
		skb_reserve(skb, LL_RESERVED_SPACE(nd));
		p = skb_put(skb, len);
		memset(p, 0, len);
		memcpy(p, fill, fl < (size_t)len ? fl : (size_t)len);
		skb->dev = nd;
		skb->protocol = htons(ETH_P_802_3);
		skb_reset_mac_header(skb);
		skb_reset_network_header(skb);
		if (dev_queue_xmit(skb) == NET_XMIT_SUCCESS)
			sent++;
	}
	pr_info("shortframe: %d of %d frames of %d bytes to %s\n", sent, count, len, dev);
	dev_put(nd);
	return -EAGAIN;
}

module_init(shortframe_init);
MODULE_LICENSE("GPL");
