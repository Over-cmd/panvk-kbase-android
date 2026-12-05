static VkResult
panvk_android_swapchain_acquire_next_image(
   struct wsi_swapchain *swapchain,
   const VkAcquireNextImageInfoKHR *info,
   uint32_t *image_index)
{
   struct panvk_android_swapchain *chain = (struct panvk_android_swapchain *)swapchain;

   mesa_loge("panvk_acq enter chain=%p count=%u next=%u sem=%p fence=%p",
             chain,
             chain ? chain->base.image_count : 0,
             chain ? chain->next_image : 0,
             info ? (void *)(uintptr_t)info->semaphore : NULL,
             info ? (void *)(uintptr_t)info->fence : NULL);

   if (chain->has_present_thread) {
      /* Only images the present thread is done with come back. */
      VkResult result =
         wsi_queue_pull(&chain->acquire_queue, image_index, info->timeout);
      if (result == VK_TIMEOUT && info->timeout == 0) {
         mesa_loge("panvk_acq exit present_thread timeout->NOT_READY idx=%u",
                   image_index ? *image_index : UINT32_MAX);
         return VK_NOT_READY;
      }
      mesa_loge("panvk_acq exit present_thread res=%d idx=%u",
                result, image_index ? *image_index : UINT32_MAX);
      return result;
   }

   uint32_t idx = chain->next_image;
   chain->next_image = (chain->next_image + 1) % chain->base.image_count;
   *image_index = idx;

   mesa_loge("panvk_acq exit idx=%u next_after=%u", idx, chain->next_image);
   return VK_SUCCESS;
}
