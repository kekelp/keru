use std::mem::size_of;
use std::ops::Range;

use crate::offset_allocator::{Allocation, Allocator};

const ADDRESS_SPACE: u32 = u32::MAX;

/// Initial size of the allocator's node pool. The pool grows when it is full.
const INITIAL_MAX_ALLOCS: u32 = 256;

/// A handle to a contiguous range of elements inside a [`GpuHeap`].
///
/// The range stays valid until [`GpuHeap::remove()`] is called on the handle.
pub(crate) struct HeapAllocation {
    allocation: Allocation<u32>,
    len: u32,
}

impl HeapAllocation {
    /// Index of the first element of the range inside the GPU buffer.
    pub fn offset(&self) -> u32 {
        self.allocation.offset
    }

    /// Number of elements in the range.
    pub fn len(&self) -> u32 {
        self.len
    }
}

/// Heap of variable-size ranges of `T` in a GPU buffer, managed by an offset allocator.
///
/// Call [`GpuHeap::load_to_gpu()`] before the GPU reads the buffer.
pub(crate) struct GpuHeap<T: bytemuck::Pod> {
    allocator: Allocator<u32>,
    buffer: wgpu::Buffer,
    buffer_capacity: u32,
    /// CPU-side copy of the buffer contents, up to the end of the last allocation.
    data: Vec<T>,
    /// Range of `data` that changed since the last upload.
    dirty_range: Option<Range<usize>>,
    label: String,
    device: wgpu::Device,
    queue: wgpu::Queue,
}

impl<T: bytemuck::Pod> GpuHeap<T> {
    /// Create a new `GpuHeap` with a GPU buffer for at least `capacity` elements.
    pub fn new(device: &wgpu::Device, queue: &wgpu::Queue, capacity: u32, label: &str) -> Self {
        assert!(size_of::<T>() as u64 % wgpu::COPY_BUFFER_ALIGNMENT == 0, "GpuHeap: size of T must be a multiple of {}", wgpu::COPY_BUFFER_ALIGNMENT);
        let capacity = capacity.max(1);

        Self {
            allocator: Allocator::with_initial_max_allocs(ADDRESS_SPACE, INITIAL_MAX_ALLOCS),
            buffer: Self::create_buffer(device, capacity, label),
            buffer_capacity: capacity,
            data: Vec::new(),
            dirty_range: None,
            label: label.to_string(),
            device: device.clone(),
            queue: queue.clone(),
        }
    }

    fn create_buffer(device: &wgpu::Device, capacity: u32, label: &str) -> wgpu::Buffer {
        device.create_buffer(&wgpu::BufferDescriptor {
            label: Some(label),
            size: size_of::<T>() as u64 * capacity as u64,
            usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        })
    }

    /// Allocate a range of `len` elements without writing anything into it.
    pub fn allocate(&mut self, len: u32) -> HeapAllocation {
        let allocation = self.allocator.allocate(len).expect("GpuHeap: out of address space");
        let end = (allocation.offset + len) as usize;
        if end > self.data.len() {
            self.data.resize(end, T::zeroed());
        }
        HeapAllocation { allocation, len }
    }

    /// Allocate a range for `data` and write `data` into it.
    pub fn insert(&mut self, data: &[T]) -> HeapAllocation {
        let handle = self.allocate(data.len() as u32);
        self.write(&handle, 0, data);
        handle
    }

    /// Free a range. The GPU contents of the range are not cleared.
    pub fn remove(&mut self, handle: HeapAllocation) {
        self.allocator.free(handle.allocation);
    }

    /// Write `data` into the range of `handle`, starting `start` elements after the start of the range.
    pub fn write(&mut self, handle: &HeapAllocation, start: u32, data: &[T]) {
        assert!(start as usize + data.len() <= handle.len as usize, "GpuHeap: write is out of the bounds of the allocation");
        if data.is_empty() {
            return;
        }
        let first = (handle.offset() + start) as usize;
        let end = first + data.len();
        self.data[first..end].copy_from_slice(data);
        self.dirty_range = Some(match self.dirty_range.take() {
            Some(dirty) => dirty.start.min(first)..dirty.end.max(end),
            None => first..end,
        });
    }

    /// Upload the changed data to the GPU. Returns true if the GPU buffer was replaced. If true, bind groups that use the buffer must be recreated.
    pub fn load_to_gpu(&mut self) -> bool {
        let Some(dirty) = self.dirty_range.take() else {
            return false;
        };

        // If the data doesn't fit in the buffer anymore, replace the buffer with a bigger one and upload all the data.
        let reallocated = self.data.len() > self.buffer_capacity as usize;
        let range = if reallocated {
            let new_capacity = (self.data.len() as u32).checked_next_power_of_two().unwrap_or(u32::MAX);
            self.buffer = Self::create_buffer(&self.device, new_capacity, &self.label);
            self.buffer_capacity = new_capacity;
            0..self.data.len()
        } else {
            dirty
        };

        let byte_offset = range.start as u64 * size_of::<T>() as u64;
        self.queue.write_buffer(&self.buffer, byte_offset, bytemuck::cast_slice(&self.data[range]));
        reallocated
    }

    pub fn buffer(&self) -> &wgpu::Buffer {
        &self.buffer
    }

    pub fn bind_group_layout_entry(binding_index: u32) -> wgpu::BindGroupLayoutEntry {
        wgpu::BindGroupLayoutEntry {
            binding: binding_index,
            visibility: wgpu::ShaderStages::FRAGMENT | wgpu::ShaderStages::VERTEX,
            ty: wgpu::BindingType::Buffer {
                ty: wgpu::BufferBindingType::Storage { read_only: true },
                has_dynamic_offset: false,
                min_binding_size: Some(std::num::NonZeroU64::new(size_of::<T>() as u64).unwrap()),
            },
            count: None,
        }
    }

    pub fn bind_group_entry(&self, binding_index: u32) -> wgpu::BindGroupEntry<'_> {
        wgpu::BindGroupEntry {
            binding: binding_index,
            resource: wgpu::BindingResource::Buffer(wgpu::BufferBinding {
                buffer: &self.buffer,
                offset: 0,
                size: None,
            }),
        }
    }
}
