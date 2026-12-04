//! Gate 7: live `nv_rs_core::rmapi` unified system-memory USERD and channel/engine lifecycle checks.

use nv_rs_abi::{CardInfo, NvStatus, PciInfo, RmControl, Wire};
use nv_rs_core::mmu::ramin::Aperture;
use nv_rs_core::rmapi::channel::{
    self as rm_channel, ContextBuffer, Engine as RmEngine, GrObject, Instance, KernelIds, PageDir,
    Phase, RamfcPolicy, RUNQUEUES,
};
use nv_rs_core::rmapi::client::{self as rm_client, UserWrites};
use nv_rs_core::rmapi::escape;
use nv_rs_core::rmapi::gpu::{
    self as rm_gpu, GpuFacts, GrFloorsweeping, CLASS_BINARY_API, CLASS_DEVICE, CLASS_SUBDEVICE,
    CMD_ARCH_INFO, CMD_MC_GET_MANUFACTURER, CMD_NUM_SUBDEVICES,
};
use nv_rs_core::rmapi::memory::{self as rm_memory, MappingContext, OsMemory, OsToken};
use nv_rs_core::rmapi::node::{Call, ControlNode, Step};
use nv_rs_core::rmapi::server::Caller;
use nv_rs_core::rmapi::slab::{RmAlloc, SlotStorage, VecStorage};
use nv_rs_core::rmapi::status as rm_status;
use nv_rs_core::rmapi::system::{self, Gpu};
use nv_rs_core::rmapi::vaspace::{CLASS_VASPACE, CMD_VA_CAPS, PARAMS_BYTES, VA_CAPS_BYTES};

use crate::nvgpu_abi::*;

struct StdRmAlloc;
struct StdSlots<T>(Vec<Option<T>>);
struct StdVec<T>(Vec<T>);

impl<T> SlotStorage<T> for StdSlots<T> {
    const EMPTY: Self = Self(Vec::new());
    #[inline]
    fn as_slice(&self) -> &[Option<T>] {
        self.0.as_slice()
    }
    #[inline]
    fn as_mut_slice(&mut self) -> &mut [Option<T>] {
        self.0.as_mut_slice()
    }
    #[inline]
    fn push_none(&mut self) -> Option<usize> {
        self.0.try_reserve(1).ok()?;
        let idx = self.0.len();
        self.0.push(None);
        Some(idx)
    }
}

impl<T> VecStorage<T> for StdVec<T> {
    const EMPTY: Self = Self(Vec::new());
    #[inline]
    fn as_slice(&self) -> &[T] {
        self.0.as_slice()
    }
    #[inline]
    fn as_mut_slice(&mut self) -> &mut [T] {
        self.0.as_mut_slice()
    }
    #[inline]
    fn clear(&mut self) {
        self.0.clear();
    }
    #[inline]
    fn try_push(&mut self, value: T) -> bool {
        if self.0.try_reserve(1).is_err() {
            return false;
        }
        self.0.push(value);
        true
    }
}

impl RmAlloc for StdRmAlloc {
    type Slots<T> = StdSlots<T>;
    type Vec<T> = StdVec<T>;
}

fn rmapi_escape_call(
    node: &mut ControlNode<8, 64, StdRmAlloc>,
    call: &Call,
    top: &mut [u8],
    params: &mut Vec<u8>,
) -> i32 {
    let mut writes = UserWrites::default();
    match node.prepare(call, top) {
        Step::Finish(rc) => rc,
        Step::Copy { len, .. } => {
            params.resize(params.len().max(len), 0);
            node.execute(call, top, &mut params[..len], &mut writes)
        }
    }
}

fn rmapi_word(bytes: &[u8], off: usize) -> u32 {
    u32::from_le_bytes(bytes[off..off + 4].try_into().unwrap())
}

fn rmapi_escape_full_call(
    node: &mut ControlNode<8, 64, StdRmAlloc>,
    os: &mut dyn OsMemory,
    engine: &mut dyn RmEngine,
    call: &Call,
    top: &mut [u8],
    params: &mut Vec<u8>,
) -> i32 {
    let mut writes = UserWrites::default();
    match node.prepare(call, top) {
        Step::Finish(rc) => rc,
        Step::Copy { len, .. } => {
            params.resize(params.len().max(len), 0);
            node.execute_full(
                os,
                engine,
                call,
                top,
                &mut params[..len],
                &mut [],
                &mut writes,
            )
        }
    }
}

struct BridgeOs {
    next_token: u64,
    next_addr: u64,
}

impl Default for BridgeOs {
    fn default() -> Self {
        Self {
            next_token: 1,
            next_addr: 0xec00_0000,
        }
    }
}

impl OsMemory for BridgeOs {
    fn alloc_pages(
        &mut self,
        _gpu: u32,
        _pages: u64,
        _align: u64,
        _contiguous: bool,
        _cache: u32,
        _node: i32,
    ) -> Result<OsToken, NvStatus> {
        let tok = self.next_token;
        self.next_token += 1;
        Ok(tok)
    }
    fn free_pages(&mut self, _: u32, _: OsToken, _: u64, _: bool, _: u32) {}
    fn kernel_map(&mut self, _: u32, _: OsToken, _: u64) -> Result<(), NvStatus> {
        Ok(())
    }
    fn kernel_unmap(&mut self, _: u32, _: OsToken) {}
    fn user_map(&mut self, _: OsToken, _: u64, _: u32, size: u64, _: u32) -> Result<u64, NvStatus> {
        let addr = self.next_addr;
        self.next_addr += size.max(0x1000).next_multiple_of(0x1000);
        Ok(addr)
    }
    fn user_unmap(&mut self, _: OsToken, _: u64) {}
    fn match_offset(&mut self, _: OsToken, _: u64) -> Option<u64> {
        Some(0)
    }
    fn add_context(&mut self, _: &MappingContext) -> NvStatus {
        NvStatus::OK
    }
    fn lock_user_pages(&mut self, _: u64, _: u64, _: bool) -> Result<OsToken, NvStatus> {
        let tok = self.next_token;
        self.next_token += 1;
        Ok(tok)
    }
    fn unlock_user_pages(&mut self, _: OsToken, _: u64, _: bool) {}
    fn lookup_user_io(&mut self, _: u64, _: u64) -> NvStatus {
        rm_status::INVALID_ADDRESS
    }
    fn register_user_pages(
        &mut self,
        _: u32,
        _: OsToken,
        _: u64,
        _: bool,
    ) -> Result<OsToken, NvStatus> {
        let tok = self.next_token;
        self.next_token += 1;
        Ok(tok)
    }
    fn unregister_user_pages(&mut self, _: u32, _: OsToken, _: u64) {}
    fn reserve_page_tables(&mut self, _: u32, _: u64, _: u64) -> NvStatus {
        NvStatus::OK
    }
    fn flush_gpu_cache(&mut self, _: u32) {}
    fn map_video(&mut self, _: u32, _: u64, _: u64, _: i32) -> Result<u64, NvStatus> {
        Err(NvStatus(0x56))
    }
    fn unmap_video(&mut self, _: u32, _: u64) {}
    fn map_register(
        &mut self,
        _: u32,
        offset: u64,
        _size: u64,
        _write_only: bool,
        _descriptor: i32,
    ) -> Result<u64, NvStatus> {
        Ok(0xec00_0000 + offset)
    }
    fn kernel_write(&mut self, _: u32, _: OsToken, _: u64, _: &[u8]) -> NvStatus {
        NvStatus::OK
    }
    fn page_dma(&mut self, _gpu: u32, pages: OsToken, page_index: u64) -> Result<u64, NvStatus> {
        Ok(0x8000_0000 + (pages << 16) + (page_index << 12))
    }
}

struct BridgeEngine {
    next_phys: u64,
    next_method_buf: u64,
}

impl Default for BridgeEngine {
    fn default() -> Self {
        Self {
            next_phys: 0x10_0000,
            next_method_buf: 0x20_0000,
        }
    }
}

impl RmEngine for BridgeEngine {
    fn present(&self, _: u32) -> bool {
        true
    }
    fn kernel_ids(&mut self, _: u32) -> KernelIds {
        KernelIds {
            channel_blocks: 0b11,
            groups: 0,
            channels: 0x1000,
        }
    }
    fn engine_runlist(&mut self, _: u32, engine: u32) -> Option<u32> {
        if engine == rm_channel::ENGINE_GR0
            || (rm_channel::ENGINE_COPY0..rm_channel::ENGINE_COPY0 + 20).contains(&engine)
        {
            Some(0)
        } else {
            None
        }
    }
    fn ramfc_policy(&mut self, _: u32) -> RamfcPolicy {
        RamfcPolicy {
            flag_3f9: false,
            engine_mode_84c: None,
            subdevice: 0,
        }
    }
    fn timestamp(&mut self, _: u32) -> [u32; 2] {
        [0x1122_3344, 0x5566_7788]
    }
    fn dummy_page(&mut self, _: u32) -> Option<u64> {
        Some(0x8_0000)
    }
    fn method_buffers_alloc(&mut self, _: u32, _: u32) -> Result<[u64; RUNQUEUES], NvStatus> {
        let a = self.next_method_buf;
        self.next_method_buf += 0x2_0000;
        Ok([a, a + 0x1_0000])
    }
    fn method_buffers_free(&mut self, _: u32, _: u32) {}
    fn instance_alloc(&mut self, _: u32, _: u32) -> Result<Instance, NvStatus> {
        let addr = self.next_phys;
        self.next_phys += 0x4000;
        Ok(Instance {
            address: addr,
            aperture: Aperture::SystemCoherent,
        })
    }
    fn instance_free(&mut self, _: u32, _: u32, _: Instance) {}
    fn instance_begin(&mut self, _: u32, _: Instance, _: Phase) -> NvStatus {
        NvStatus::OK
    }
    fn instance_end(&mut self, _: u32, _: Instance, _: Phase) {}
    fn instance_zero(&mut self, _: u32, _: Instance, _: u32, _: u32) -> NvStatus {
        NvStatus::OK
    }
    fn instance_write(&mut self, _: u32, _: Instance, _: &[(u32, u32)]) -> NvStatus {
        NvStatus::OK
    }
    fn instance_write64(&mut self, _: u32, _: Instance, _: u32, _: u64) -> NvStatus {
        NvStatus::OK
    }
    fn instance_flush(&mut self, _: u32, _: Instance) {}
    fn instance_modify(&mut self, _: u32, _: Instance, _: u32, _: u32, _: u32) -> NvStatus {
        NvStatus::OK
    }
    fn userd_clear(&mut self, _: u32, _: u64, _: u32) -> NvStatus {
        NvStatus::OK
    }
    fn bind(&mut self, _: u32, _: u32, _: u32) -> NvStatus {
        NvStatus::OK
    }
    fn enable(&mut self, _: u32, _: u32) -> NvStatus {
        NvStatus::OK
    }
    fn disable(&mut self, _: u32, _: u32) -> NvStatus {
        NvStatus::OK
    }
    fn channel_idle(&mut self, _: u32, _: u32) {}
    fn unbind(&mut self, _: u32, _: u32) -> NvStatus {
        NvStatus::OK
    }
    fn channel_status(&mut self, _: u32, _: u32) -> u32 {
        0
    }
    fn bus_flush(&mut self, _: u32) {}
    fn runlist_flush(&mut self, _: u32) {}
    fn runlist_begin(&mut self, _: u32, _: u32) -> NvStatus {
        NvStatus::OK
    }
    fn runlist_group(&mut self, _: u32, _: [u32; 4]) -> NvStatus {
        NvStatus::OK
    }
    fn runlist_channel(&mut self, _: u32, _: [u32; 4]) -> NvStatus {
        NvStatus::OK
    }
    fn runlist_submit(&mut self, _: u32, _: u32) -> NvStatus {
        NvStatus::OK
    }
    fn timeslice_fields(&mut self, _: u32, _: u64) -> Result<(u8, u8), NvStatus> {
        Ok((
            rm_channel::DEFAULT_TIMESLICE_TIMEOUT,
            rm_channel::DEFAULT_TIMESLICE_SCALE,
        ))
    }
    fn set_timeslice(&mut self, _: u32, _: Option<u32>, _: u32, _: u64) -> NvStatus {
        NvStatus::OK
    }
    fn preempt_group(&mut self, _: u32, _: u32, _: bool, _: Option<u32>) -> NvStatus {
        NvStatus::OK
    }
    fn gr_object_alloc(&mut self, _: u32, _: &GrObject) -> NvStatus {
        NvStatus::OK
    }
    fn gr_object_free(&mut self, _: u32, _: &GrObject) {}
    fn gr_context_buffers(
        &mut self,
        _: u32,
        _: u32,
        _: &mut [ContextBuffer; 16],
    ) -> Result<usize, NvStatus> {
        Ok(0)
    }
}

fn rmapi_rm_control(
    node: &mut ControlNode<8, 64, StdRmAlloc>,
    who: &Caller,
    client: u32,
    object: u32,
    cmd: u32,
    params: &mut Vec<u8>,
) -> Result<NvStatus, String> {
    let ctl = RmControl {
        h_client: client,
        h_object: object,
        cmd,
        flags: 0,
        params: 0x1000,
        params_size: params.len() as u32,
        status: 0,
    };
    let mut top = [0u8; RmControl::SIZE];
    ctl.encode(&mut top)
        .map_err(|e| format!("RmControl::encode failed: {e:?}"))?;
    let call = Call {
        caller: *who,
        escape: escape::RM_CONTROL,
        control_node: true,
    };
    let rc = rmapi_escape_call(node, &call, &mut top, params);
    if rc != 0 {
        return Err(format!("RM_CONTROL(0x{cmd:08x}) ioctl rc={rc}"));
    }
    let out = RmControl::decode(&top).map_err(|e| format!("RmControl::decode failed: {e:?}"))?;
    Ok(NvStatus(out.status))
}

pub(crate) fn run_gate7(chars: &GpuCharsSummary) -> Result<(), String> {
    let mut node = Box::new(ControlNode::<8, 64, StdRmAlloc>::new());
    let boot0 = ((chars.arch >> 4) << 24) | ((chars.impl_ & 0xf) << 20) | (chars.rev & 0xff);
    let mut facts = GpuFacts::new(boot0, 0x15b0_10de, 0x15b0_10de, (chars.rev & 0xff) as u8);
    let tpc_mask = if chars.num_tpc_per_gpc == 0 || chars.num_tpc_per_gpc >= 32 {
        0xf
    } else {
        (1u32 << chars.num_tpc_per_gpc) - 1
    };
    facts.gr_fs = Some(GrFloorsweeping {
        gpc_mask: chars.gpc_mask,
        tpc_masks: [tpc_mask, 0, 0, 0, 0, 0, 0, 0],
    });

    let gpu = Gpu {
        card: CardInfo {
            valid: 0,
            pci_info: PciInfo {
                domain: 0,
                bus: 0,
                slot: 0,
                function: 0,
                vendor_id: 0x10de,
                device_id: 0x15b0,
            },
            gpu_id: GV11B_CHIP_ID,
            interrupt_line: 0,
            reg_address: 0x1700_0000,
            reg_size: 0x0100_0000,
            fb_address: 0,
            fb_size: 0,
            minor_number: 0,
            dev_name: [0; 10],
        },
        extra: 0,
        excluded: false,
        attached: None,
        facts: Some(facts),
        opens: 0,
    };
    node.gpus
        .add(gpu)
        .map_err(|e| format!("GpuTable::add failed: {e}"))?;

    // 1. NV_ESC_CARD_INFO on control node
    let who = Caller {
        owner: 0x1000,
        pid: 1,
        admin: false,
        gpu_access: 1,
        pinned: false,
    };
    let mut card_buf = [0u8; CardInfo::SIZE];
    let rc = rmapi_escape_call(
        &mut node,
        &Call {
            caller: who,
            escape: system::ESC_CARD_INFO,
            control_node: true,
        },
        &mut card_buf,
        &mut Vec::new(),
    );
    if rc != 0 {
        return Err(format!("NV_ESC_CARD_INFO failed: rc={rc}"));
    }
    let card =
        CardInfo::decode(&card_buf).map_err(|e| format!("CardInfo::decode failed: {e:?}"))?;
    if card.valid != 1 || card.gpu_id != GV11B_CHIP_ID || card.pci_info.vendor_id != 0x10de {
        return Err(format!("unexpected CardInfo: {card:?}"));
    }

    // 2. Open device node and allocate client -> device (0x80) -> subdevice (0x2080)
    node.gpu_open(0)
        .map_err(|e| format!("ControlNode::gpu_open(0) failed: {e}"))?;

    let mut root_req = [0u8; 0x30];
    let rc = rmapi_escape_call(
        &mut node,
        &Call {
            caller: who,
            escape: escape::RM_ALLOC,
            control_node: true,
        },
        &mut root_req,
        &mut Vec::new(),
    );
    if rc != 0 || rmapi_word(&root_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC root client failed: rc={rc} status=0x{:x}",
            rmapi_word(&root_req, 40)
        ));
    }
    let client = rmapi_word(&root_req, 8);

    let mut dev_params = vec![0u8; 56];
    dev_params[4..8].copy_from_slice(&client.to_le_bytes());
    dev_params[48] = 2;
    let mut dev_req = [0u8; 0x30];
    dev_req[0..4].copy_from_slice(&client.to_le_bytes());
    dev_req[4..8].copy_from_slice(&client.to_le_bytes());
    dev_req[12..16].copy_from_slice(&CLASS_DEVICE.to_le_bytes());
    dev_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_call(
        &mut node,
        &Call {
            caller: who,
            escape: escape::RM_ALLOC,
            control_node: true,
        },
        &mut dev_req,
        &mut dev_params,
    );
    if rc != 0 || rmapi_word(&dev_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_DEVICE failed: rc={rc} status=0x{:x}",
            rmapi_word(&dev_req, 40)
        ));
    }
    let device = rmapi_word(&dev_req, 8);

    let mut sub_params = vec![0u8; 4];
    let mut sub_req = [0u8; 0x30];
    sub_req[0..4].copy_from_slice(&client.to_le_bytes());
    sub_req[4..8].copy_from_slice(&device.to_le_bytes());
    sub_req[12..16].copy_from_slice(&CLASS_SUBDEVICE.to_le_bytes());
    sub_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_call(
        &mut node,
        &Call {
            caller: who,
            escape: escape::RM_ALLOC,
            control_node: true,
        },
        &mut sub_req,
        &mut sub_params,
    );
    if rc != 0 || rmapi_word(&sub_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_SUBDEVICE failed: rc={rc} status=0x{:x}",
            rmapi_word(&sub_req, 40)
        ));
    }
    let subdevice = rmapi_word(&sub_req, 8);

    let mut bin_params = vec![0u8; 4];
    let mut bin_req = [0u8; 0x30];
    bin_req[0..4].copy_from_slice(&client.to_le_bytes());
    bin_req[4..8].copy_from_slice(&subdevice.to_le_bytes());
    bin_req[12..16].copy_from_slice(&CLASS_BINARY_API.to_le_bytes());
    bin_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_call(
        &mut node,
        &Call {
            caller: who,
            escape: escape::RM_ALLOC,
            control_node: true,
        },
        &mut bin_req,
        &mut bin_params,
    );
    if rc != 0 || rmapi_word(&bin_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_BINARY_API failed: rc={rc} status=0x{:x}",
            rmapi_word(&bin_req, 40)
        ));
    }

    // 3. Client-level RM_CONTROL queries via ControlNode
    let mut p_probed = vec![0u8; 384];
    let st = rmapi_rm_control(
        &mut node,
        &who,
        client,
        client,
        rm_client::CMD_PROBED_IDS,
        &mut p_probed,
    )?;
    if st != NvStatus::OK || rmapi_word(&p_probed, 0) != GV11B_CHIP_ID {
        return Err(format!(
            "CMD_PROBED_IDS failed: {st:?} id0=0x{:x}",
            rmapi_word(&p_probed, 0)
        ));
    }

    let mut p_attached = vec![0u8; 128];
    let st = rmapi_rm_control(
        &mut node,
        &who,
        client,
        client,
        rm_client::CMD_ATTACHED_IDS,
        &mut p_attached,
    )?;
    if st != NvStatus::OK || rmapi_word(&p_attached, 0) != GV11B_CHIP_ID {
        return Err(format!(
            "CMD_ATTACHED_IDS failed: {st:?} id0=0x{:x}",
            rmapi_word(&p_attached, 0)
        ));
    }

    let mut p_id_info = vec![0u8; 32];
    p_id_info[0..4].copy_from_slice(&GV11B_CHIP_ID.to_le_bytes());
    let st = rmapi_rm_control(
        &mut node,
        &who,
        client,
        client,
        rm_client::CMD_ID_INFO_V2,
        &mut p_id_info,
    )?;
    if st != NvStatus::OK {
        return Err(format!("CMD_ID_INFO_V2 failed: {st:?}"));
    }

    // 4. Direct GV11B GpuFacts chip/floorsweeping queries via nv_rs_core::rmapi::gpu
    let gv11b_facts = node
        .gpus
        .facts_mut(GV11B_CHIP_ID)
        .ok_or_else(|| "facts_mut(GV11B) returned None".to_string())?;
    let mut p_arch = [0u8; 16];
    let st = rm_gpu::arch_info(gv11b_facts, &mut p_arch);
    let arch_out = rmapi_word(&p_arch, 0);
    let impl_out = rmapi_word(&p_arch, 4);
    let rev_out = rmapi_word(&p_arch, 8);
    if st != NvStatus::OK
        || arch_out != chars.arch
        || impl_out != chars.impl_
        || rev_out != (chars.rev & 0xff)
    {
        return Err(format!(
            "rm_gpu::arch_info mismatch: {st:?} arch=0x{arch_out:x} impl=0x{impl_out:x} rev=0x{rev_out:x}"
        ));
    }

    let gr_fs = gv11b_facts.gr_fs.expect("gr_fs populated");
    let mut p_grmgr = [0u8; 32];
    p_grmgr[0..2].copy_from_slice(&1u16.to_le_bytes()); // numQueries = 1
    p_grmgr[8..10].copy_from_slice(&1u16.to_le_bytes()); // queryType = 1 (GPC_MASK)
    let st = rm_gpu::grmgr_fs_info(&gr_fs, &mut p_grmgr);
    let gpc_mask_out = rmapi_word(&p_grmgr, 16);
    if st != NvStatus::OK || gpc_mask_out != chars.gpc_mask {
        return Err(format!(
            "rm_gpu::grmgr_fs_info mismatch: {st:?} gpc_mask=0x{gpc_mask_out:x}"
        ));
    }

    // Verify unlocked ControlNode device & subdevice RM_CONTROL handlers on 0x15b (GV11B Volta).
    let mut p_num_sub = vec![0u8; 4];
    let st_sub = rmapi_rm_control(
        &mut node,
        &who,
        client,
        device,
        CMD_NUM_SUBDEVICES,
        &mut p_num_sub,
    )?;
    let num_sub = rmapi_word(&p_num_sub, 0);
    if st_sub != NvStatus::OK || num_sub != 1 {
        return Err(format!(
            "CMD_NUM_SUBDEVICES on 0x15b failed: {st_sub:?} count={num_sub} (expected OK, 1)"
        ));
    }

    let mut p_mfg = vec![0u8; 4];
    let st_mfg = rmapi_rm_control(
        &mut node,
        &who,
        client,
        subdevice,
        CMD_MC_GET_MANUFACTURER,
        &mut p_mfg,
    )?;
    let mfg = rmapi_word(&p_mfg, 0);
    if st_mfg != NvStatus::OK || mfg != 0x10de {
        return Err(format!(
            "CMD_MC_GET_MANUFACTURER on 0x15b failed: {st_mfg:?} mfg=0x{mfg:x} (expected OK, 0x10de)"
        ));
    }

    let mut p_sub_arch = vec![0u8; 16];
    let st_sub_arch = rmapi_rm_control(
        &mut node,
        &who,
        client,
        subdevice,
        CMD_ARCH_INFO,
        &mut p_sub_arch,
    )?;
    if st_sub_arch != NvStatus::OK
        || rmapi_word(&p_sub_arch, 0) != chars.arch
        || rmapi_word(&p_sub_arch, 4) != chars.impl_
        || rmapi_word(&p_sub_arch, 8) != (chars.rev & 0xff)
    {
        return Err(format!(
            "subdevice CMD_ARCH_INFO on 0x15b failed: {st_sub_arch:?}"
        ));
    }

    let mut va_params = vec![0u8; PARAMS_BYTES];
    va_params[4..8].copy_from_slice(&0x48u32.to_le_bytes()); // FLAG_EXTERNALLY_OWNED | FLAG_PAGE_FAULTING
    let mut va_req = [0u8; 0x30];
    va_req[0..4].copy_from_slice(&client.to_le_bytes());
    va_req[4..8].copy_from_slice(&device.to_le_bytes());
    va_req[12..16].copy_from_slice(&CLASS_VASPACE.to_le_bytes());
    va_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_call(
        &mut node,
        &Call {
            caller: who,
            escape: escape::RM_ALLOC,
            control_node: true,
        },
        &mut va_req,
        &mut va_params,
    );
    if rc != 0 || rmapi_word(&va_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_VASPACE (0x90f1) on 0x15b failed: rc={rc} status=0x{:x}",
            rmapi_word(&va_req, 40)
        ));
    }
    let vaspace = rmapi_word(&va_req, 8);

    let mut p_va_caps = vec![0u8; VA_CAPS_BYTES];
    p_va_caps[164..168].copy_from_slice(&vaspace.to_le_bytes());
    let st_va_caps =
        rmapi_rm_control(&mut node, &who, client, device, CMD_VA_CAPS, &mut p_va_caps)?;
    let va_bits_rm = rmapi_word(&p_va_caps, 0);
    if st_va_caps != NvStatus::OK || va_bits_rm != 49 {
        return Err(format!(
            "CMD_VA_CAPS on 0x15b failed: {st_va_caps:?} vaBitCount={va_bits_rm}"
        ));
    }

    // 5. Full GV11B channel & engine RMAPI lifecycle (0xa06c -> 0x9067 -> 0xc36f -> 0xc3c0/0xc3b5/0xc361).
    let st_pdb = node.classes.set_page_directory(
        client,
        vaspace,
        Some(PageDir {
            address: 0x7_fdf6_4000,
            entries: 4,
            sysmem: true,
        }),
    );
    if st_pdb != NvStatus::OK {
        return Err(format!("set_page_directory(GV11B) failed: {st_pdb:?}"));
    }

    let mut bridge_os = BridgeOs::default();
    let mut bridge_engine = BridgeEngine::default();
    let rm_call = Call {
        caller: who,
        escape: escape::RM_ALLOC,
        control_node: true,
    };

    let mut userd_params = vec![0u8; rm_memory::PARAMS];
    userd_params[0..4].copy_from_slice(&device.to_le_bytes());
    userd_params[4..8].copy_from_slice(&0xdu32.to_le_bytes());
    userd_params[8..12].copy_from_slice(&0xc001u32.to_le_bytes());
    userd_params[24..28].copy_from_slice(&0x3a00_0000u32.to_le_bytes());
    userd_params[64..72].copy_from_slice(&0x20_0000u64.to_le_bytes());
    let mut userd_req = [0u8; 0x30];
    userd_req[0..4].copy_from_slice(&client.to_le_bytes());
    userd_req[4..8].copy_from_slice(&device.to_le_bytes());
    userd_req[12..16].copy_from_slice(&rm_memory::CLASS_SYSTEM.to_le_bytes());
    userd_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &rm_call,
        &mut userd_req,
        &mut userd_params,
    );
    if rc != 0 || rmapi_word(&userd_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_SYSTEM USERD on 0x15b failed: rc={rc} status=0x{:x}",
            rmapi_word(&userd_req, 40)
        ));
    }
    let userd_mem = rmapi_word(&userd_req, 8);

    let mut sys_params = vec![0u8; rm_memory::PARAMS];
    sys_params[0..4].copy_from_slice(&device.to_le_bytes());
    sys_params[4..8].copy_from_slice(&0xdu32.to_le_bytes());
    sys_params[8..12].copy_from_slice(&0xc001u32.to_le_bytes());
    sys_params[24..28].copy_from_slice(&0x3a00_0000u32.to_le_bytes());
    sys_params[64..72].copy_from_slice(&0x1000u64.to_le_bytes());
    let mut notif_req = [0u8; 0x30];
    notif_req[0..4].copy_from_slice(&client.to_le_bytes());
    notif_req[4..8].copy_from_slice(&device.to_le_bytes());
    notif_req[12..16].copy_from_slice(&rm_memory::CLASS_SYSTEM.to_le_bytes());
    notif_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &rm_call,
        &mut notif_req,
        &mut sys_params,
    );
    if rc != 0 || rmapi_word(&notif_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_SYSTEM notifier on 0x15b failed: rc={rc} status=0x{:x}",
            rmapi_word(&notif_req, 40)
        ));
    }
    let notifier = rmapi_word(&notif_req, 8);

    let mut grp_params = vec![0u8; rm_channel::GROUP_PARAMS];
    grp_params[12..16].copy_from_slice(&rm_channel::ENGINE_GR0.to_le_bytes());
    let mut grp_req = [0u8; 0x30];
    grp_req[0..4].copy_from_slice(&client.to_le_bytes());
    grp_req[4..8].copy_from_slice(&device.to_le_bytes());
    grp_req[12..16].copy_from_slice(&rm_channel::CLASS_GROUP.to_le_bytes());
    grp_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &rm_call,
        &mut grp_req,
        &mut grp_params,
    );
    if rc != 0 || rmapi_word(&grp_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_GROUP (0xa06c) failed: rc={rc} status=0x{:x}",
            rmapi_word(&grp_req, 40)
        ));
    }
    let tsg = rmapi_word(&grp_req, 8);

    let mut share_params = vec![0u8; rm_channel::SHARE_PARAMS];
    share_params[0..4].copy_from_slice(&vaspace.to_le_bytes());
    share_params[4..8].copy_from_slice(&rm_channel::SHARE_ASYNC.to_le_bytes());
    let mut share_req = [0u8; 0x30];
    share_req[0..4].copy_from_slice(&client.to_le_bytes());
    share_req[4..8].copy_from_slice(&tsg.to_le_bytes());
    share_req[12..16].copy_from_slice(&rm_channel::CLASS_SHARE.to_le_bytes());
    share_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &rm_call,
        &mut share_req,
        &mut share_params,
    );
    if rc != 0 || rmapi_word(&share_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_SHARE (0x9067) failed: rc={rc} status=0x{:x}",
            rmapi_word(&share_req, 40)
        ));
    }
    let share = rmapi_word(&share_req, 8);

    let mut ch_params = vec![0u8; rm_channel::CHANNEL_PARAMS];
    ch_params[0..4].copy_from_slice(&notifier.to_le_bytes());
    ch_params[4..8].copy_from_slice(&userd_mem.to_le_bytes());
    ch_params[8..16].copy_from_slice(&0x2_0040_0000u64.to_le_bytes());
    ch_params[16..20].copy_from_slice(&0x400u32.to_le_bytes());
    ch_params[24..28].copy_from_slice(&share.to_le_bytes());
    ch_params[32..36].copy_from_slice(&userd_mem.to_le_bytes());
    ch_params[64..72].copy_from_slice(&0x2000u64.to_le_bytes());
    let mut ch_req = [0u8; 0x30];
    ch_req[0..4].copy_from_slice(&client.to_le_bytes());
    ch_req[4..8].copy_from_slice(&tsg.to_le_bytes());
    ch_req[12..16].copy_from_slice(&rm_channel::CLASS_CHANNEL.to_le_bytes());
    ch_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &rm_call,
        &mut ch_req,
        &mut ch_params,
    );
    if rc != 0 || rmapi_word(&ch_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_CHANNEL (0xc36f) failed: rc={rc} status=0x{:x}",
            rmapi_word(&ch_req, 40)
        ));
    }
    let rm_ch = rmapi_word(&ch_req, 8);

    let mut comp_params = vec![0u8; 16];
    let mut comp_req = [0u8; 0x30];
    comp_req[0..4].copy_from_slice(&client.to_le_bytes());
    comp_req[4..8].copy_from_slice(&rm_ch.to_le_bytes());
    comp_req[12..16].copy_from_slice(&rm_channel::CLASS_COMPUTE.to_le_bytes());
    comp_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &rm_call,
        &mut comp_req,
        &mut comp_params,
    );
    if rc != 0 || rmapi_word(&comp_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_COMPUTE (0xc3c0) failed: rc={rc} status=0x{:x}",
            rmapi_word(&comp_req, 40)
        ));
    }
    let rm_comp = rmapi_word(&comp_req, 8);

    let mut copy_params = vec![0u8; 8];
    copy_params[4..8].copy_from_slice(&1u32.to_le_bytes());
    let mut copy_req = [0u8; 0x30];
    copy_req[0..4].copy_from_slice(&client.to_le_bytes());
    copy_req[4..8].copy_from_slice(&rm_ch.to_le_bytes());
    copy_req[12..16].copy_from_slice(&rm_channel::CLASS_COPY.to_le_bytes());
    copy_req[16..24].copy_from_slice(&0x1000u64.to_le_bytes());
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &rm_call,
        &mut copy_req,
        &mut copy_params,
    );
    if rc != 0 || rmapi_word(&copy_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_COPY (0xc3b5) failed: rc={rc} status=0x{:x}",
            rmapi_word(&copy_req, 40)
        ));
    }
    let rm_copy = rmapi_word(&copy_req, 8);

    let mut um_req = [0u8; 0x30];
    um_req[0..4].copy_from_slice(&client.to_le_bytes());
    um_req[4..8].copy_from_slice(&subdevice.to_le_bytes());
    um_req[12..16].copy_from_slice(&rm_memory::CLASS_USERMODE.to_le_bytes());
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &rm_call,
        &mut um_req,
        &mut Vec::new(),
    );
    if rc != 0 || rmapi_word(&um_req, 40) != NvStatus::OK.0 {
        return Err(format!(
            "RM_ALLOC CLASS_USERMODE (0xc361) failed: rc={rc} status=0x{:x}",
            rmapi_word(&um_req, 40)
        ));
    }
    let rm_um = rmapi_word(&um_req, 8);

    let mut ceid_params = vec![0u8; 16];
    ceid_params[0..4].copy_from_slice(&rm_comp.to_le_bytes());
    let ctl_call = Call {
        caller: who,
        escape: escape::RM_CONTROL,
        control_node: true,
    };
    let mut ctl_top = [0u8; RmControl::SIZE];
    RmControl {
        h_client: client,
        h_object: rm_ch,
        cmd: rm_channel::CMD_CLASS_ENGINE_ID,
        flags: 0,
        params: 0x1000,
        params_size: 16,
        status: 0,
    }
    .encode(&mut ctl_top)
    .map_err(|e| format!("RmControl encode: {e:?}"))?;
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &ctl_call,
        &mut ctl_top,
        &mut ceid_params,
    );
    let ctl_out = RmControl::decode(&ctl_top).map_err(|e| format!("RmControl decode: {e:?}"))?;
    if rc != 0
        || ctl_out.status != NvStatus::OK.0
        || rmapi_word(&ceid_params, 4) != rm_channel::CLASS_COMPUTE
    {
        return Err(format!(
            "CMD_CLASS_ENGINE_ID on 0x15b failed: rc={rc} st=0x{:x} class=0x{:x}",
            ctl_out.status,
            rmapi_word(&ceid_params, 4)
        ));
    }

    let mut tok_params = vec![0u8; 4];
    RmControl {
        h_client: client,
        h_object: rm_ch,
        cmd: rm_channel::CMD_WORK_SUBMIT_TOKEN,
        flags: 0,
        params: 0x1000,
        params_size: 4,
        status: 0,
    }
    .encode(&mut ctl_top)
    .map_err(|e| format!("RmControl encode: {e:?}"))?;
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &ctl_call,
        &mut ctl_top,
        &mut tok_params,
    );
    let tok_out = RmControl::decode(&ctl_top).map_err(|e| format!("RmControl decode: {e:?}"))?;
    let work_token = rmapi_word(&tok_params, 0);
    if rc != 0 || tok_out.status != NvStatus::OK.0 || work_token != 0x10 {
        return Err(format!(
            "CMD_WORK_SUBMIT_TOKEN on 0x15b failed: rc={rc} st=0x{:x} tok=0x{work_token:x}",
            tok_out.status
        ));
    }

    node.classes.channels.set_context_bound(client, rm_ch, true);
    let mut sched_params = vec![1u8, 0u8, 0u8];
    RmControl {
        h_client: client,
        h_object: tsg,
        cmd: rm_channel::CMD_SCHEDULE,
        flags: 0,
        params: 0x1000,
        params_size: 3,
        status: 0,
    }
    .encode(&mut ctl_top)
    .map_err(|e| format!("RmControl encode: {e:?}"))?;
    let rc = rmapi_escape_full_call(
        &mut node,
        &mut bridge_os,
        &mut bridge_engine,
        &ctl_call,
        &mut ctl_top,
        &mut sched_params,
    );
    let sched_out = RmControl::decode(&ctl_top).map_err(|e| format!("RmControl decode: {e:?}"))?;
    if rc != 0 || sched_out.status != NvStatus::OK.0 {
        return Err(format!(
            "CMD_SCHEDULE (0xa06c0101) on 0x15b failed: rc={rc} st=0x{:x}",
            sched_out.status
        ));
    }

    for obj in [
        rm_um, rm_copy, rm_comp, rm_ch, share, tsg, notifier, userd_mem,
    ] {
        let mut free_top = [0u8; 0x10];
        free_top[0..4].copy_from_slice(&client.to_le_bytes());
        free_top[8..12].copy_from_slice(&obj.to_le_bytes());
        let free_call = Call {
            caller: who,
            escape: escape::RM_FREE,
            control_node: true,
        };
        let mut empty = Vec::new();
        let frc = rmapi_escape_full_call(
            &mut node,
            &mut bridge_os,
            &mut bridge_engine,
            &free_call,
            &mut free_top,
            &mut empty,
        );
        if frc != 0 || rmapi_word(&free_top, 12) != NvStatus::OK.0 {
            return Err(format!(
                "RM_FREE(0x{obj:x}) failed: rc={frc} st=0x{:x}",
                rmapi_word(&free_top, 12)
            ));
        }
    }

    let _ = node.close(who.owner);
    let _ = node.gpu_release(0);

    println!(
        "PASS  Gate 7: nv_rs_core::rmapi self-test NvStatus::OK (ESC_CARD_INFO gpu_id=0x{:x}, \
         RM_ALLOC 0x41/0x80/0x2080/0x2081/0x90f1/0x3e/0xa06c/0x9067/0xc36f/0xc3c0/0xc3b5/0xc361, \
         PROBED/ATTACHED_IDS=0x{:x}, device NUM_SUBDEVICES={num_sub} VA_BITS={va_bits_rm}, \
         subdevice MFG=0x{mfg:04x}, ARCH_INFO=0x{arch_out:x}/0x{impl_out:x}/0x{rev_out:x}, \
         GPC_MASK=0x{gpc_mask_out:x}, work_token=0x{work_token:x}, sysmem_userd CMD_SCHEDULE=OK, sm_72)",
        card.gpu_id,
        rmapi_word(&p_probed, 0),
    );
    Ok(())
}
