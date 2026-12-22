/**************************************************************************/
/*  compressed_texture.cpp                                                */
/**************************************************************************/
/*                         This file is part of:                          */
/*                             GODOT ENGINE                               */
/*                        https://godotengine.org                         */
/**************************************************************************/
/* Copyright (c) 2014-present Godot Engine contributors (see AUTHORS.md). */
/* Copyright (c) 2007-2014 Juan Linietsky, Ariel Manzur.                  */
/*                                                                        */
/* Permission is hereby granted, free of charge, to any person obtaining  */
/* a copy of this software and associated documentation files (the        */
/* "Software"), to deal in the Software without restriction, including    */
/* without limitation the rights to use, copy, modify, merge, publish,    */
/* distribute, sublicense, and/or sell copies of the Software, and to     */
/* permit persons to whom the Software is furnished to do so, subject to  */
/* the following conditions:                                              */
/*                                                                        */
/* The above copyright notice and this permission notice shall be         */
/* included in all copies or substantial portions of the Software.        */
/*                                                                        */
/* THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,        */
/* EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF     */
/* MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. */
/* IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY   */
/* CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,   */
/* TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE      */
/* SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.                 */
/**************************************************************************/

#include "compressed_texture.h"

#include "core/io/file_access.h"
#include "core/io/resource_loader.h"
#include "core/object/class_db.h"
#include "scene/resources/bit_map.h"
#include "servers/rendering/rendering_server.h"
#include "servers/rendering/storage/texture_page_cache.h"

Error CompressedTexture2D::_load_data(const String &p_path, int &r_width, int &r_height, Ref<Image> &image, bool &r_request_3d, bool &r_request_normal, bool &r_request_roughness, int &mipmap_limit, int p_tail_size, RenderingServerTypes::TextureStreamingSource &r_streaming) {
	alpha_cache.unref();

	ERR_FAIL_COND_V(image.is_null(), ERR_INVALID_PARAMETER);

	Ref<FileAccess> f = FileAccess::open(p_path, FileAccess::READ);
	ERR_FAIL_COND_V_MSG(f.is_null(), ERR_CANT_OPEN, vformat("Unable to open file: %s.", p_path));

	uint8_t header[4];
	f->get_buffer(header, 4);
	if (header[0] != 'G' || header[1] != 'S' || header[2] != 'T' || header[3] != '2') {
		ERR_FAIL_V_MSG(ERR_FILE_CORRUPT, "Compressed texture file is corrupt (Bad header).");
	}

	uint32_t version = f->get_32();

	if (version > FORMAT_VERSION) {
		ERR_FAIL_V_MSG(ERR_FILE_CORRUPT, "Compressed texture file is too new.");
	}
	r_width = f->get_32();
	r_height = f->get_32();
	uint32_t df = f->get_32(); //data format

	//skip reserved
	mipmap_limit = int(f->get_32());
	//reserved
	f->get_32();
	f->get_32();
	f->get_32();

#ifdef TOOLS_ENABLED

	r_request_3d = request_3d_callback && df & FORMAT_BIT_DETECT_3D;
	r_request_roughness = request_roughness_callback && df & FORMAT_BIT_DETECT_ROUGNESS;
	r_request_normal = request_normal_callback && df & FORMAT_BIT_DETECT_NORMAL;

#else

	r_request_3d = false;
	r_request_roughness = false;
	r_request_normal = false;

#endif

	int skip_mips = 0;
	r_streaming = RenderingServerTypes::TextureStreamingSource();
	if (p_tail_size > 0) {
		const uint64_t image_position = f->get_position();
		const ImageHeader image_header = read_image_header(f);
		f->seek(image_position);

		skip_mips = get_streaming_tail_mip(image_header, p_tail_size);
		if (skip_mips > 0) {
			r_streaming.load = load_mips_from_path;
			r_streaming.path = p_path;
			r_streaming.width = image_header.width;
			r_streaming.height = image_header.height;
			r_streaming.mipmaps = image_header.mipmaps + 1;

			const int virtual_size = RS::get_singleton()->texture_streaming_get_virtual_texture_size();
			if (virtual_size > 0 && MAX(image_header.width, image_header.height) >= virtual_size && can_load_pages(image_header)) {
				Vector<RenderingServerTypes::TextureStreamingPage> pages;
				for (uint32_t mip = TexturePageCache::get_first_single_page_mip(image_header.width, image_header.height); mip < TexturePageCache::get_mip_count(image_header.width, image_header.height); mip++) {
					pages.push_back({ uint8_t(mip), 0, 0 });
				}
				r_streaming.small_pages = load_pages_from_path(p_path, pages, TexturePageCache::PAGE_SIZE, TexturePageCache::PAGE_BORDER);
				if (!r_streaming.small_pages.is_empty()) {
					r_streaming.load_pages = load_pages_from_path;
				}
			}
		}
	}

	image = load_image_from_file(f, skip_mips);

	if (image.is_null() || image->is_empty()) {
		return ERR_CANT_OPEN;
	}

	return OK;
}

CompressedTexture2D::ImageHeader CompressedTexture2D::read_image_header(const Ref<FileAccess> &p_file) {
	ImageHeader header;
	header.data_format = p_file->get_32();
	header.width = p_file->get_16();
	header.height = p_file->get_16();
	header.mipmaps = p_file->get_32();
	header.format = Image::Format(p_file->get_32());
	return header;
}

Error CompressedTexture2D::skip_image(const Ref<FileAccess> &p_file) {
	const ImageHeader header = read_image_header(p_file);
	if (header.data_format == DATA_FORMAT_IMAGE) {
		ERR_FAIL_INDEX_V(header.format, Image::FORMAT_MAX, ERR_FILE_CORRUPT);
		p_file->seek(p_file->get_position() + Image::get_image_data_size(header.width, header.height, header.format, header.mipmaps > 0));
		return OK;
	}
	// The others store the size in front of the data. PNG and WebP have one file per mip.
	const uint32_t count = header.data_format == DATA_FORMAT_BASIS_UNIVERSAL ? 1 : header.mipmaps + 1;
	for (uint32_t i = 0; i < count; i++) {
		const uint32_t size = p_file->get_32();
		ERR_FAIL_COND_V(p_file->eof_reached(), ERR_FILE_CORRUPT);
		p_file->seek(p_file->get_position() + size);
	}
	return OK;
}

int CompressedTexture2D::get_streaming_tail_mip(const ImageHeader &p_header, int p_tail_size) {
	// Basis Universal stores the whole chain as one blob, so there is nothing to gain from skipping mips.
	if (p_header.mipmaps == 0 || p_header.data_format == DATA_FORMAT_BASIS_UNIVERSAL) {
		return 0;
	}
	ERR_FAIL_INDEX_V(p_header.format, Image::FORMAT_MAX, 0);
	if (int(p_header.mipmaps) != Image::get_image_required_mipmaps(p_header.width, p_header.height, p_header.format)) {
		return 0; // Not a full chain, or a damaged file.
	}

	const int block = Image::is_format_compressed(p_header.format) ? Image::get_format_block_size(p_header.format) : 1;
	return get_streaming_tail_mip(p_header.width, p_header.height, p_header.mipmaps, block, p_tail_size);
}

int CompressedTexture2D::get_streaming_tail_mip(int p_width, int p_height, int p_mipmaps, int p_block_size, int p_tail_size) {
	// Every mip that can become the first one of a texture must be made of whole blocks, as some graphics APIs
	// require it.
	int w = p_width;
	int h = p_height;
	int mip = 0;
	while (mip < p_mipmaps && MAX(w, h) > p_tail_size) {
		w = MAX(w >> 1, 1);
		h = MAX(h >> 1, 1);
		if (w % p_block_size != 0 || h % p_block_size != 0) {
			break;
		}
		mip++;
	}
	return mip;
}

Vector<Ref<Image>> CompressedTexture2D::load_mips_from_path(const String &p_path, int p_first_layer, int p_layer_count, int p_skip_mips) {
	ERR_FAIL_COND_V(p_first_layer != 0 || p_layer_count != 1, Vector<Ref<Image>>());

	Ref<FileAccess> f = FileAccess::open(p_path, FileAccess::READ);
	ERR_FAIL_COND_V_MSG(f.is_null(), Vector<Ref<Image>>(), vformat("Unable to open file: %s.", p_path));

	uint8_t magic[4];
	f->get_buffer(magic, 4);
	ERR_FAIL_COND_V_MSG(memcmp(magic, "GST2", 4) != 0 || f->get_32() > FORMAT_VERSION, Vector<Ref<Image>>(), vformat("Compressed texture file is corrupt or too new: %s.", p_path));

	// Version was just read. Skip the size, flags, mipmap limit and reserved fields.
	f->seek(f->get_position() + 7 * sizeof(uint32_t));
	const Ref<Image> image = load_image_from_file(f, p_skip_mips);
	if (image.is_null() || image->is_empty()) {
		return Vector<Ref<Image>>();
	}
	return { image };
}

bool CompressedTexture2D::can_load_pages(const ImageHeader &p_header) {
	// PNG and WebP can only be read as a whole.
	if (p_header.data_format != DATA_FORMAT_IMAGE || !TexturePageCache::is_size_supported(p_header.width, p_header.height)) {
		return false;
	}
	ERR_FAIL_INDEX_V(p_header.format, Image::FORMAT_MAX, false);
	// Larger blocks can't repeat the smallest mips.
	const int block = Image::is_format_compressed(p_header.format) ? Image::get_format_block_size(p_header.format) : 1;
	return block <= (1 << TexturePageCache::SMALLEST_MIP_SIZE_LOG2) && int(p_header.mipmaps) == Image::get_image_required_mipmaps(p_header.width, p_header.height, p_header.format);
}

Vector<Vector<uint8_t>> CompressedTexture2D::load_pages_from_path(const String &p_path, const Vector<RenderingServerTypes::TextureStreamingPage> &p_pages, int p_page_size, int p_border) {
	using Pages = Vector<Vector<uint8_t>>;

	Ref<FileAccess> f = FileAccess::open(p_path, FileAccess::READ);
	ERR_FAIL_COND_V_MSG(f.is_null(), Pages(), vformat("Unable to open file: %s.", p_path));
	uint8_t magic[4];
	f->get_buffer(magic, 4);
	ERR_FAIL_COND_V_MSG(memcmp(magic, "GST2", 4) != 0 || f->get_32() > FORMAT_VERSION, Pages(), vformat("Compressed texture file is corrupt or too new: %s.", p_path));
	// Version was just read. Skip the size, flags, mipmap limit and reserved fields.
	f->seek(f->get_position() + 7 * sizeof(uint32_t));
	const ImageHeader header = read_image_header(f);
	ERR_FAIL_COND_V(!can_load_pages(header), Pages());

	// Everything below counts in blocks, which are single pixels in formats that aren't compressed.
	const int block = Image::is_format_compressed(header.format) ? Image::get_format_block_size(header.format) : 1;
	ERR_FAIL_COND_V(p_page_size % block != 0 || p_border % block != 0, Pages());
	const int64_t block_bytes = Image::get_image_data_size(block, block, header.format, false);
	const int size = (p_page_size + 2 * p_border) / block;
	const uint64_t image_position = f->get_position();

	Pages pages;
	pages.resize(p_pages.size());
	for (int i = 0; i < p_pages.size(); i++) {
		const RenderingServerTypes::TextureStreamingPage &page = p_pages[i];
		ERR_FAIL_COND_V(page.mip > header.mipmaps, Pages());
		const int width = Math::division_round_up(MAX(header.width >> page.mip, 1), block);
		const int height = Math::division_round_up(MAX(header.height >> page.mip, 1), block);
		const uint64_t mip_position = image_position + Image::get_image_mipmap_offset(header.width, header.height, header.format, page.mip);

		pages.write[i].resize(size * size * block_bytes);
		uint8_t *write = pages.write[i].ptrw();
		for (int y = 0; y < size; y++) {
			const int from_y = Math::posmod((page.y * p_page_size - p_border) / block + y, height);
			for (int x = 0; x < size;) {
				const int from_x = Math::posmod((page.x * p_page_size - p_border) / block + x, width);
				const int count = MIN(size - x, width - from_x);
				const uint64_t bytes = count * block_bytes;
				f->seek(mip_position + (uint64_t(from_y) * width + from_x) * block_bytes);
				ERR_FAIL_COND_V_MSG(f->get_buffer(write, bytes) != bytes, Pages(), vformat("Compressed texture file is too short: %s.", p_path));
				write += bytes;
				x += count;
			}
		}
	}
	return pages;
}

void CompressedTexture2D::set_path(const String &p_path, bool p_take_over) {
	if (texture.is_valid()) {
		RenderingServer::get_singleton()->texture_set_path(texture, p_path);
	}

	Resource::set_path(p_path, p_take_over);
}

void CompressedTexture2D::_requested_3d(void *p_ud) {
	CompressedTexture2D *ct = (CompressedTexture2D *)p_ud;
	Ref<CompressedTexture2D> ctex(ct);
	ERR_FAIL_NULL(request_3d_callback);
	request_3d_callback(ctex);
}

void CompressedTexture2D::_requested_roughness(void *p_ud, const String &p_normal_path, RSE::TextureDetectRoughnessChannel p_roughness_channel) {
	CompressedTexture2D *ct = (CompressedTexture2D *)p_ud;
	Ref<CompressedTexture2D> ctex(ct);
	ERR_FAIL_NULL(request_roughness_callback);
	request_roughness_callback(ctex, p_normal_path, p_roughness_channel);
}

void CompressedTexture2D::_requested_normal(void *p_ud) {
	CompressedTexture2D *ct = (CompressedTexture2D *)p_ud;
	Ref<CompressedTexture2D> ctex(ct);
	ERR_FAIL_NULL(request_normal_callback);
	request_normal_callback(ctex);
}

CompressedTexture2D::TextureFormatRequestCallback CompressedTexture2D::request_3d_callback = nullptr;
CompressedTexture2D::TextureFormatRoughnessRequestCallback CompressedTexture2D::request_roughness_callback = nullptr;
CompressedTexture2D::TextureFormatRequestCallback CompressedTexture2D::request_normal_callback = nullptr;

Image::Format CompressedTexture2D::get_format() const {
	return format;
}

Error CompressedTexture2D::load(const String &p_path) {
	int lw, lh;
	Ref<Image> image;
	image.instantiate();

	bool request_3d;
	bool request_normal;
	bool request_roughness;
	int mipmap_limit;

	// With texture streaming, only the smallest mips are read here. The renderer reads the others when they are needed.
	RenderingServerTypes::TextureStreamingSource streaming;
	const int tail_size = RS::get_singleton()->texture_streaming_get_tail_size();

	Error err = _load_data(p_path, lw, lh, image, request_3d, request_normal, request_roughness, mipmap_limit, tail_size, streaming);
	if (err) {
		return err;
	}

	RID new_texture = RS::get_singleton()->texture_2d_create(image);
	if (lw || lh) {
		RS::get_singleton()->texture_set_size_override(new_texture, lw, lh);
	}
	if (streaming.load) {
		RS::get_singleton()->texture_set_streaming_source(new_texture, streaming);
	}
	if (texture.is_valid()) {
		RS::get_singleton()->texture_replace(texture, new_texture);
	} else {
		texture = new_texture;
	}

	w = lw;
	h = lh;
	path_to_file = p_path;
	format = image->get_format();

	if (get_path().is_empty()) {
		//temporarily set path if no path set for resource, helps find errors
		RenderingServer::get_singleton()->texture_set_path(texture, p_path);
	}

#ifdef TOOLS_ENABLED

	if (request_3d) {
		//print_line("request detect 3D at " + p_path);
		RS::get_singleton()->texture_set_detect_3d_callback(texture, _requested_3d, this);
	} else {
		//print_line("not requesting detect 3D at " + p_path);
		RS::get_singleton()->texture_set_detect_3d_callback(texture, nullptr, nullptr);
	}

	if (request_roughness) {
		//print_line("request detect srgb at " + p_path);
		RS::get_singleton()->texture_set_detect_roughness_callback(texture, _requested_roughness, this);
	} else {
		//print_line("not requesting detect srgb at " + p_path);
		RS::get_singleton()->texture_set_detect_roughness_callback(texture, nullptr, nullptr);
	}

	if (request_normal) {
		//print_line("request detect srgb at " + p_path);
		RS::get_singleton()->texture_set_detect_normal_callback(texture, _requested_normal, this);
	} else {
		//print_line("not requesting detect normal at " + p_path);
		RS::get_singleton()->texture_set_detect_normal_callback(texture, nullptr, nullptr);
	}

#endif
	notify_property_list_changed();
	emit_changed();
	return OK;
}

String CompressedTexture2D::get_load_path() const {
	return path_to_file;
}

int CompressedTexture2D::get_width() const {
	return w;
}

int CompressedTexture2D::get_height() const {
	return h;
}

RID CompressedTexture2D::get_rid() const {
	if (!texture.is_valid()) {
		texture = RS::get_singleton()->texture_2d_placeholder_create();
	}
	return texture;
}

void CompressedTexture2D::draw(RID p_canvas_item, const Point2 &p_pos, const Color &p_modulate, bool p_transpose) const {
	if ((w | h) == 0) {
		return;
	}
	RenderingServer::get_singleton()->canvas_item_add_texture_rect(p_canvas_item, Rect2(p_pos, Size2(w, h)), texture, false, p_modulate, p_transpose);
}

void CompressedTexture2D::draw_rect(RID p_canvas_item, const Rect2 &p_rect, bool p_tile, const Color &p_modulate, bool p_transpose) const {
	if ((w | h) == 0) {
		return;
	}
	RenderingServer::get_singleton()->canvas_item_add_texture_rect(p_canvas_item, p_rect, texture, p_tile, p_modulate, p_transpose);
}

void CompressedTexture2D::draw_rect_region(RID p_canvas_item, const Rect2 &p_rect, const Rect2 &p_src_rect, const Color &p_modulate, bool p_transpose, bool p_clip_uv) const {
	if ((w | h) == 0) {
		return;
	}
	RenderingServer::get_singleton()->canvas_item_add_texture_rect_region(p_canvas_item, p_rect, texture, p_src_rect, p_modulate, p_transpose, p_clip_uv);
}

bool CompressedTexture2D::has_alpha() const {
	return false;
}

Ref<Image> CompressedTexture2D::get_image() const {
	if (texture.is_valid()) {
		return RS::get_singleton()->texture_2d_get(texture);
	} else {
		return Ref<Image>();
	}
}

bool CompressedTexture2D::is_pixel_opaque(int p_x, int p_y) const {
	if (alpha_cache.is_null()) {
		Ref<Image> img = get_image();
		if (img.is_valid()) {
			if (img->is_compressed()) { //must decompress, if compressed
				Ref<Image> decom = img->duplicate();
				decom->decompress();
				img = decom;
			}

			alpha_cache.instantiate();
			alpha_cache->create_from_image_alpha(img);
		}
	}

	if (alpha_cache.is_valid()) {
		int aw = int(alpha_cache->get_size().width);
		int ah = int(alpha_cache->get_size().height);
		if (aw == 0 || ah == 0) {
			return true;
		}

		int x = p_x * aw / w;
		int y = p_y * ah / h;

		x = CLAMP(x, 0, aw - 1);
		y = CLAMP(y, 0, ah - 1);

		return alpha_cache->get_bit(x, y);
	}

	return true;
}

void CompressedTexture2D::reload_from_file() {
	String path = get_path();
	if (!path.is_resource_file()) {
		return;
	}

	path = ResourceLoader::path_remap(path); //remap for translation
	path = ResourceLoader::import_remap(path); //remap for import
	if (!path.is_resource_file()) {
		return;
	}

	load(path);
}

Ref<Image> CompressedTexture2D::load_image_from_file(Ref<FileAccess> f, int p_skip_mips) {
	const ImageHeader header = read_image_header(f);
	const int mipmaps = header.mipmaps;
	const Image::Format format = header.format;

	// The smallest mip is always returned.
	const int skip_mips = CLAMP(p_skip_mips, 0, mipmaps);
	const int w = MAX(header.width >> skip_mips, 1);
	const int h = MAX(header.height >> skip_mips, 1);

	if (header.data_format == DATA_FORMAT_PNG || header.data_format == DATA_FORMAT_WEBP) {
		//look for a PNG or WebP file inside

		//mipmaps need to be read independently, they will be later combined
		Vector<Ref<Image>> mipmap_images;
		uint64_t total_size = 0;

		for (int i = 0; i < mipmaps + 1; i++) {
			uint32_t size = f->get_32();

			if (i < skip_mips) {
				f->seek(f->get_position() + size);
				continue;
			}

			Vector<uint8_t> pv;
			pv.resize(size);
			{
				uint8_t *wr = pv.ptrw();
				f->get_buffer(wr, size);
			}

			Ref<Image> img;
			if (header.data_format == DATA_FORMAT_PNG && Image::png_unpacker) {
				img = Image::png_unpacker(pv);
			} else if (header.data_format == DATA_FORMAT_WEBP && Image::webp_unpacker) {
				img = Image::webp_unpacker(pv);
			}

			ERR_FAIL_COND_V(img.is_null() || img->is_empty(), Ref<Image>());
			// If the image is compressed and its format doesn't match the desired format, return an empty reference.
			// This is done to avoid recompressing the image on load.
			ERR_FAIL_COND_V(img->is_compressed() && format != img->get_format(), Ref<Image>());

			// The format will actually be the format of the header,
			// as it may have changed on compression.
			if (format != img->get_format()) {
				// Convert the image to the desired format.
				// Note: We are not decompressing the image here, just changing its format.
				// It's important that all images in the texture array share the same format for correct rendering.
				img->convert(format);
			}

			total_size += img->get_data().size();

			mipmap_images.push_back(img);
		}

		if (mipmap_images.size() == 1) {
			//only one image (which will most likely be the case anyway for this format)
			return mipmap_images[0];
		}

		//rarer use case, but needs to be supported
		Vector<uint8_t> img_data;
		img_data.resize(total_size);

		{
			uint8_t *wr = img_data.ptrw();

			int64_t ofs = 0;
			for (const Ref<Image> &mipmap_image : mipmap_images) {
				const Vector<uint8_t> id = mipmap_image->get_data();
				memcpy(&wr[ofs], id.ptr(), id.size());
				ofs += id.size();
			}
		}

		return Image::create_from_data(w, h, true, format, img_data);

	} else if (header.data_format == DATA_FORMAT_BASIS_UNIVERSAL) {
		uint32_t size = f->get_32();
		Vector<uint8_t> pv;
		pv.resize(size);
		{
			uint8_t *wr = pv.ptrw();
			f->get_buffer(wr, size);
		}
		Ref<Image> img = Image::basis_universal_unpacker(pv);
		ERR_FAIL_COND_V(img.is_null() || img->is_empty(), Ref<Image>());
		return img;

	} else if (header.data_format == DATA_FORMAT_IMAGE) {
		ERR_FAIL_INDEX_V(format, Image::FORMAT_MAX, Ref<Image>());

		int64_t size = Image::get_image_data_size(header.width, header.height, format, mipmaps > 0);
		if (skip_mips > 0) {
			const int64_t ofs = Image::get_image_mipmap_offset(header.width, header.height, format, skip_mips);
			f->seek(f->get_position() + ofs);
			size -= ofs;
		}

		Vector<uint8_t> data;
		data.resize(size);
		f->get_buffer(data.ptrw(), size);

		return Image::create_from_data(w, h, skip_mips < mipmaps, format, data);
	}

	return Ref<Image>();
}

void CompressedTexture2D::_bind_methods() {
	ClassDB::bind_method(D_METHOD("load", "path"), &CompressedTexture2D::load);
	ClassDB::bind_method(D_METHOD("get_load_path"), &CompressedTexture2D::get_load_path);

	ADD_PROPERTY(PropertyInfo(Variant::STRING, "load_path", PROPERTY_HINT_FILE, "*.ctex"), "load", "get_load_path");
}

CompressedTexture2D::~CompressedTexture2D() {
	if (texture.is_valid()) {
		ERR_FAIL_NULL(RenderingServer::get_singleton());
		RS::get_singleton()->free_rid(texture);
	}
}

void CompressedTexture3D::set_path(const String &p_path, bool p_take_over) {
	if (texture.is_valid()) {
		RenderingServer::get_singleton()->texture_set_path(texture, p_path);
	}

	Resource::set_path(p_path, p_take_over);
}

Image::Format CompressedTexture3D::get_format() const {
	return format;
}

Error CompressedTexture3D::_load_data(const String &p_path, Vector<Ref<Image>> &r_data, Image::Format &r_format, int &r_width, int &r_height, int &r_depth, bool &r_mipmaps) {
	Ref<FileAccess> f = FileAccess::open(p_path, FileAccess::READ);
	ERR_FAIL_COND_V_MSG(f.is_null(), ERR_CANT_OPEN, vformat("Unable to open file: %s.", p_path));

	uint8_t header[4];
	f->get_buffer(header, 4);
	ERR_FAIL_COND_V(header[0] != 'G' || header[1] != 'S' || header[2] != 'T' || header[3] != 'L', ERR_FILE_UNRECOGNIZED);

	//stored as compressed textures (used for lossless and lossy compression)
	uint32_t version = f->get_32();

	if (version > FORMAT_VERSION) {
		ERR_FAIL_V_MSG(ERR_FILE_CORRUPT, "Compressed texture file is too new.");
	}

	r_depth = f->get_32(); //depth
	f->get_32(); //ignored (mode)
	f->get_32(); // ignored (data format)

	f->get_32(); //ignored
	int mipmap_count = f->get_32();
	f->get_32(); //ignored
	f->get_32(); //ignored

	r_mipmaps = mipmap_count != 0;

	r_data.clear();

	for (int i = 0; i < (r_depth + mipmap_count); i++) {
		Ref<Image> image = CompressedTexture2D::load_image_from_file(f);
		ERR_FAIL_COND_V(image.is_null() || image->is_empty(), ERR_CANT_OPEN);
		if (i == 0) {
			r_format = image->get_format();
			r_width = image->get_width();
			r_height = image->get_height();
		}
		r_data.push_back(image);
	}

	return OK;
}

Error CompressedTexture3D::load(const String &p_path) {
	Vector<Ref<Image>> data;

	int tw, th, td;
	Image::Format tfmt;
	bool tmm;

	Error err = _load_data(p_path, data, tfmt, tw, th, td, tmm);
	if (err) {
		return err;
	}

	if (texture.is_valid()) {
		RID new_texture = RS::get_singleton()->texture_3d_create(tfmt, tw, th, td, tmm, data);
		RS::get_singleton()->texture_replace(texture, new_texture);
	} else {
		texture = RS::get_singleton()->texture_3d_create(tfmt, tw, th, td, tmm, data);
	}

	w = tw;
	h = th;
	d = td;
	mipmaps = tmm;
	format = tfmt;

	path_to_file = p_path;

	if (get_path().is_empty()) {
		//temporarily set path if no path set for resource, helps find errors
		RenderingServer::get_singleton()->texture_set_path(texture, p_path);
	}

	notify_property_list_changed();
	emit_changed();
	return OK;
}

String CompressedTexture3D::get_load_path() const {
	return path_to_file;
}

int CompressedTexture3D::get_width() const {
	return w;
}

int CompressedTexture3D::get_height() const {
	return h;
}

int CompressedTexture3D::get_depth() const {
	return d;
}

bool CompressedTexture3D::has_mipmaps() const {
	return mipmaps;
}

RID CompressedTexture3D::get_rid() const {
	if (!texture.is_valid()) {
		texture = RS::get_singleton()->texture_3d_placeholder_create();
	}
	return texture;
}

Vector<Ref<Image>> CompressedTexture3D::get_data() const {
	if (texture.is_valid()) {
		return RS::get_singleton()->texture_3d_get(texture);
	} else {
		return Vector<Ref<Image>>();
	}
}

void CompressedTexture3D::reload_from_file() {
	String path = get_path();
	if (!path.is_resource_file()) {
		return;
	}

	path = ResourceLoader::path_remap(path); //remap for translation
	path = ResourceLoader::import_remap(path); //remap for import
	if (!path.is_resource_file()) {
		return;
	}

	load(path);
}

void CompressedTexture3D::_bind_methods() {
	ClassDB::bind_method(D_METHOD("load", "path"), &CompressedTexture3D::load);
	ClassDB::bind_method(D_METHOD("get_load_path"), &CompressedTexture3D::get_load_path);

	ADD_PROPERTY(PropertyInfo(Variant::STRING, "load_path", PROPERTY_HINT_FILE, "*.ctex"), "load", "get_load_path");
}

CompressedTexture3D::~CompressedTexture3D() {
	if (texture.is_valid()) {
		ERR_FAIL_NULL(RenderingServer::get_singleton());
		RS::get_singleton()->free_rid(texture);
	}
}

void CompressedTextureLayered::set_path(const String &p_path, bool p_take_over) {
	if (texture.is_valid()) {
		RenderingServer::get_singleton()->texture_set_path(texture, p_path);
	}

	Resource::set_path(p_path, p_take_over);
}

Image::Format CompressedTextureLayered::get_format() const {
	return format;
}

Error CompressedTextureLayered::_read_header(const Ref<FileAccess> &p_file, uint32_t &r_layer_count, uint32_t &r_layered_type, int &r_mipmap_limit) {
	uint8_t header[4];
	p_file->get_buffer(header, 4);
	if (header[0] != 'G' || header[1] != 'S' || header[2] != 'T' || header[3] != 'L') {
		ERR_FAIL_V_MSG(ERR_FILE_CORRUPT, "Compressed texture layered file is corrupt (Bad header).");
	}

	uint32_t version = p_file->get_32();

	if (version > FORMAT_VERSION) {
		ERR_FAIL_V_MSG(ERR_FILE_CORRUPT, "Compressed texture file is too new.");
	}

	r_layer_count = p_file->get_32();
	r_layered_type = p_file->get_32();

	p_file->get_32(); //data format
	r_mipmap_limit = int(p_file->get_32());
	//reserved
	p_file->get_32();
	p_file->get_32();
	p_file->get_32();

	return OK;
}

Vector<Ref<Image>> CompressedTextureLayered::load_mips_from_path(const String &p_path, int p_first_layer, int p_layer_count, int p_skip_mips) {
	Ref<FileAccess> f = FileAccess::open(p_path, FileAccess::READ);
	ERR_FAIL_COND_V_MSG(f.is_null(), Vector<Ref<Image>>(), vformat("Unable to open file: %s.", p_path));

	uint32_t layer_count = 0;
	uint32_t type = 0;
	int mipmap_limit = 0;
	if (_read_header(f, layer_count, type, mipmap_limit) != OK) {
		return Vector<Ref<Image>>();
	}
	ERR_FAIL_COND_V(p_first_layer < 0 || p_layer_count < 1 || int64_t(p_first_layer) + p_layer_count > layer_count, Vector<Ref<Image>>());
	for (int i = 0; i < p_first_layer; i++) {
		if (CompressedTexture2D::skip_image(f) != OK) {
			return Vector<Ref<Image>>();
		}
	}
	Vector<Ref<Image>> images;
	for (int i = 0; i < p_layer_count; i++) {
		const Ref<Image> image = CompressedTexture2D::load_image_from_file(f, p_skip_mips);
		if (image.is_null() || image->is_empty()) {
			return Vector<Ref<Image>>();
		}
		images.push_back(image);
	}
	return images;
}

Error CompressedTextureLayered::_load_data(const String &p_path, Vector<Ref<Image>> &images, int &mipmap_limit, int p_tail_size, RenderingServerTypes::TextureStreamingSource &r_streaming) {
	ERR_FAIL_COND_V(images.size() != 0, ERR_INVALID_PARAMETER);

	Ref<FileAccess> f = FileAccess::open(p_path, FileAccess::READ);
	ERR_FAIL_COND_V_MSG(f.is_null(), ERR_CANT_OPEN, vformat("Unable to open file: %s.", p_path));

	uint32_t layer_count = 0;
	uint32_t type = 0;
	Error err = _read_header(f, layer_count, type, mipmap_limit);
	if (err != OK) {
		return err;
	}
	ERR_FAIL_COND_V((int)type != layered_type, ERR_INVALID_DATA);

	int skip_mips = 0;
	r_streaming = RenderingServerTypes::TextureStreamingSource();
	if (p_tail_size > 0 && layer_count > 0 && layered_type == LAYERED_TYPE_2D_ARRAY) {
		const uint64_t image_position = f->get_position();
		const CompressedTexture2D::ImageHeader image_header = CompressedTexture2D::read_image_header(f);
		f->seek(image_position);

		skip_mips = CompressedTexture2D::get_streaming_tail_mip(image_header, p_tail_size);
		if (skip_mips > 0) {
			r_streaming.load = load_mips_from_path;
			r_streaming.path = p_path;
			r_streaming.width = image_header.width;
			r_streaming.height = image_header.height;
			r_streaming.mipmaps = image_header.mipmaps + 1;
			r_streaming.layers = layer_count;
			r_streaming.layered = true;
		}
	}

	images.resize(layer_count);

	for (uint32_t i = 0; i < layer_count; i++) {
		Ref<Image> image = CompressedTexture2D::load_image_from_file(f, skip_mips);
		ERR_FAIL_COND_V(image.is_null() || image->is_empty(), ERR_CANT_OPEN);
		images.write[i] = image;
	}

	return OK;
}

Error CompressedTextureLayered::load(const String &p_path) {
	Vector<Ref<Image>> images;

	int mipmap_limit;

	// With texture streaming, only the smallest mips are read here. The renderer reads the others when they are needed.
	RenderingServerTypes::TextureStreamingSource streaming;
	const int tail_size = RS::get_singleton()->texture_streaming_get_tail_size();

	Error err = _load_data(p_path, images, mipmap_limit, tail_size, streaming);
	if (err) {
		return err;
	}

	RID new_texture = RS::get_singleton()->texture_2d_layered_create(images, RSE::TextureLayeredType(layered_type));
	if (streaming.load) {
		RS::get_singleton()->texture_set_streaming_source(new_texture, streaming);
	}
	if (texture.is_valid()) {
		RS::get_singleton()->texture_replace(texture, new_texture);
	} else {
		texture = new_texture;
	}

	w = streaming.load ? streaming.width : images[0]->get_width();
	h = streaming.load ? streaming.height : images[0]->get_height();
	mipmaps = streaming.load || images[0]->has_mipmaps();
	format = images[0]->get_format();
	layers = images.size();

	path_to_file = p_path;

	if (get_path().is_empty()) {
		//temporarily set path if no path set for resource, helps find errors
		RenderingServer::get_singleton()->texture_set_path(texture, p_path);
	}

	notify_property_list_changed();
	emit_changed();
	return OK;
}

String CompressedTextureLayered::get_load_path() const {
	return path_to_file;
}

int CompressedTextureLayered::get_width() const {
	return w;
}

int CompressedTextureLayered::get_height() const {
	return h;
}

int CompressedTextureLayered::get_layers() const {
	return layers;
}

bool CompressedTextureLayered::has_mipmaps() const {
	return mipmaps;
}

TextureLayered::LayeredType CompressedTextureLayered::get_layered_type() const {
	return layered_type;
}

RID CompressedTextureLayered::get_rid() const {
	if (!texture.is_valid()) {
		texture = RS::get_singleton()->texture_2d_layered_placeholder_create(RSE::TextureLayeredType(layered_type));
	}
	return texture;
}

Ref<Image> CompressedTextureLayered::get_layer_data(int p_layer) const {
	if (texture.is_valid()) {
		ERR_FAIL_INDEX_V(p_layer, get_layers(), Ref<Image>());
		return RS::get_singleton()->texture_2d_layer_get(texture, p_layer);
	} else {
		return Ref<Image>();
	}
}

void CompressedTextureLayered::reload_from_file() {
	String path = get_path();
	if (!path.is_resource_file()) {
		return;
	}

	path = ResourceLoader::path_remap(path); //remap for translation
	path = ResourceLoader::import_remap(path); //remap for import
	if (!path.is_resource_file()) {
		return;
	}

	load(path);
}

void CompressedTextureLayered::_bind_methods() {
	ClassDB::bind_method(D_METHOD("load", "path"), &CompressedTextureLayered::load);
	ClassDB::bind_method(D_METHOD("get_load_path"), &CompressedTextureLayered::get_load_path);

	ADD_PROPERTY(PropertyInfo(Variant::STRING, "load_path", PROPERTY_HINT_FILE, "*.ctex"), "load", "get_load_path");
}

CompressedTextureLayered::CompressedTextureLayered(LayeredType p_type) {
	layered_type = p_type;
}

CompressedTextureLayered::~CompressedTextureLayered() {
	if (texture.is_valid()) {
		ERR_FAIL_NULL(RenderingServer::get_singleton());
		RS::get_singleton()->free_rid(texture);
	}
}
