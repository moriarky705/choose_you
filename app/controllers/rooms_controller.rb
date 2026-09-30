# frozen_string_literal: true

class RoomsController < ApplicationController
  MAX_PARTICIPANTS = 100
  RATE_LIMIT_STORE = ActiveSupport::Cache::MemoryStore.new
  RATE_LIMIT_MESSAGE = 'アクセスが集中しています。しばらく待ってからもう一度お試しください。'

  before_action :load_room, only: %i[show join select updates leave remove_participant]

  rate_limit to: 10, within: 10.minutes, store: RATE_LIMIT_STORE, name: 'create', only: :create,
    with: -> { redirect_to root_path, alert: RATE_LIMIT_MESSAGE }
  rate_limit to: 60, within: 1.minute, store: RATE_LIMIT_STORE, name: 'join', only: :join,
    with: -> { redirect_to room_path(params[:id]), alert: RATE_LIMIT_MESSAGE }
  rate_limit to: 30, within: 1.minute, store: RATE_LIMIT_STORE, name: 'find', only: :find,
    with: -> { redirect_to root_path, alert: RATE_LIMIT_MESSAGE }

  def new
  end

  def find
    code = params[:code].to_s.strip.downcase

    if code.match?(/\A[a-z0-9]{6}\z/) && RoomRegistry.room_exists?(code)
      redirect_to room_path(code)
    else
      redirect_to root_path, alert: 'ルームが見つかりません。コードを確認してください。'
    end
  end

  def create
    require_param!(:owner_name)
    owner_name = normalize_name(params[:owner_name])
    return redirect_to root_path, alert: '名前を入力してください' if owner_name.blank?

    room, owner_token = RoomRegistry.create_room(owner_name:)
    set_secure_cookie(owner_cookie_key(room.id), owner_token)
    redirect_to room_path(room.id)
  end

  def show
    # 部屋の存在確認を強化（デバッグログ追加）
    Rails.logger.info "🔍 Room lookup: id=#{params[:id]}, @room=#{@room.present? ? 'found' : 'nil'}, registry_exists=#{RoomRegistry.room_exists?(params[:id])}"

    unless @room && RoomRegistry.room_exists?(@room.id)
      Rails.logger.warn "❌ Room not found: id=#{params[:id]}, @room=#{@room.present?}, registry_exists=#{RoomRegistry.room_exists?(params[:id])}"
      return redirect_to root_path, alert: '部屋が見つかりません。部屋が削除されたか、セッションが期限切れの可能性があります。'
    end

    if params[:owner_token].present? || params[:participant_token].present?
      adopt_legacy_token_params
      return redirect_to room_path(@room.id, count: params[:count].presence)
    end

    authorized_user = authorization_service.authorized_user

    if authorized_user.nil?
      render :join_form and return
    end

    setup_show_variables(authorized_user)
  end

  def join
    Rails.logger.info "🚪 Join attempt: room_id=#{params[:id]}, already_joined=#{already_joined?}"
    
    return redirect_to_room_if_already_joined if already_joined?

    require_param!(:name)
    name = normalize_name(params[:name])
    return redirect_to room_path(params[:id]), alert: '名前を入力してください' if name.blank?

    if RoomRegistry.participant_list(params[:id]).size - 1 >= MAX_PARTICIPANTS
      return redirect_to room_path(params[:id]), alert: "このルームは参加者が上限（#{MAX_PARTICIPANTS}人）に達しています"
    end

    participant = RoomRegistry.add_participant(room_id: params[:id], name:)
    
    Rails.logger.info "👤 Participant created: #{participant.present? ? 'success' : 'failed'}, room_exists=#{RoomRegistry.room_exists?(params[:id])}"
    
    if participant
      store_participant_cookie(participant.token)
      ActionCableBroadcastService.broadcast_participants_update(params[:id])
    end
    
    redirect_to room_path(params[:id])
  end

  def select
    return head :forbidden unless authorization_service.owner_access?

    include_owner = include_owner_param
    exclude_winners = params[:exclude_winners] == '1'

    validation_error = validate_selection_params(include_owner:, exclude_winners:)
    return validation_error if validation_error

    count = params[:count].to_i
    selected = RoomRegistry.select_random(room_id: params[:id], count:, include_owner:, exclude_winners:)

    if selected.empty?
      return render_selection_error(count, '抽選できませんでした。もう一度お試しください')
    end

    room = RoomRegistry.find_room(params[:id])
    selection = room.last_selection

    # 抽選結果を配信
    ActionCableBroadcastService.broadcast_selection_update(params[:id], selection, room.history)
    # 参加者リストも同時に再配信（UIの整合性を保つため）
    ActionCableBroadcastService.broadcast_participants_update(params[:id])

    respond_to do |format|
      format.json do
        render json: {
          ok: true,
          selection: { id: selection[:id], number: selection[:number], selected: selection[:selected], count: selection[:count] },
          history: ActionCableBroadcastService.compact_history(room.history)
        }
      end
      format.html { redirect_to room_path(params[:id], count: count) }
    end
  end

  def updates
    return head :not_found unless @room

    render json: room_updates_data
  end

  def leave
    unless @room
      return redirect_to root_path, alert: '部屋が見つかりません。部屋が削除されたか、セッションが期限切れの可能性があります。'
    end

    unless authorization_service.participant_access?
      return redirect_to room_path(@room.id)
    end

    token = cookies.signed[participant_cookie_key(@room.id)]
    RoomRegistry.remove_participant(room_id: @room.id, token: token)

    cookies.delete(participant_cookie_key(@room.id))
    ActionCableBroadcastService.broadcast_participants_update(@room.id)

    redirect_to root_path, notice: 'ルームから退出しました'
  end

  def remove_participant
    unless @room
      return render json: { error: '部屋が見つかりません' }, status: :not_found
    end

    unless authorization_service.owner_access?
      return render json: { error: '権限がありません' }, status: :forbidden
    end

    if @room.owner_id.present? && params[:participant_id] == @room.owner_id
      return render json: { error: 'オーナーは削除できません' }, status: :unprocessable_entity
    end

    removed = RoomRegistry.remove_participant(room_id: @room.id, participant_id: params[:participant_id])

    if removed.nil?
      return render json: { error: '参加者が見つかりません' }, status: :not_found
    end

    ActionCableBroadcastService.broadcast_participants_update(@room.id)
    render json: { ok: true }
  end

  private

  def require_param!(key)
    raise ActionController::ParameterMissing.new(key) unless params.key?(key)
  end

  def normalize_name(raw)
    return '' unless raw.is_a?(String)

    raw.strip.gsub(/\s+/, ' ')[0, 20]
  end

  def load_room
    @room = RoomRegistry.find_room(params[:id])
    Rails.logger.info "🏠 Load room: id=#{params[:id]}, found=#{@room.present?}"
  end

  def authorization_service
    @authorization_service ||= RoomAuthorizationService.new(@room, cookies)
  end

  def adopt_legacy_token_params
    owner_token = params[:owner_token]
    if owner_token.present? && ActiveSupport::SecurityUtils.secure_compare(owner_token, @room.owner_token)
      set_secure_cookie(owner_cookie_key(@room.id), owner_token)
    end

    participant_token = params[:participant_token]
    if participant_token.present?
      participant = @room.participants.find { |p| ActiveSupport::SecurityUtils.secure_compare(participant_token, p.token) }
      set_secure_cookie(participant_cookie_key(@room.id), participant_token) if participant
    end
  end

  def setup_show_variables(authorized_user)
    @owner_view = authorized_user.owner?
    @participant = authorized_user.participant? ? authorized_user : nil
    @participants = RoomRegistry.participant_list(@room.id)
    @last_selection = @room.last_selection
    @last_count = params[:count]&.to_i || 1
    @self_id = authorized_user.id
    @history = @room.history || []
  end

  def redirect_to_room_if_already_joined
    existing_token = cookies.signed[participant_cookie_key(params[:id])]
    return false if existing_token.blank?

    existing_participant = RoomRegistry.participant_list(params[:id]).find { |p| ActiveSupport::SecurityUtils.secure_compare(existing_token, p.token) }
    if existing_participant
      redirect_to room_path(params[:id])
      return true
    end
    false
  end

  def already_joined?
    existing_token = cookies.signed[participant_cookie_key(params[:id])]
    return false if existing_token.blank?

    RoomRegistry.participant_list(params[:id]).any? { |p| ActiveSupport::SecurityUtils.secure_compare(existing_token, p.token) }
  end

  def store_participant_cookie(token)
    set_secure_cookie(participant_cookie_key(params[:id]), token)
  end

  def include_owner_param
    params.key?(:include_owner) ? params[:include_owner] == '1' : true
  end

  def validate_selection_params(include_owner:, exclude_winners:)
    count = params[:count].to_i
    pool = RoomRegistry.draw_pool(room_id: params[:id], include_owner:, exclude_winners:)

    if count <= 0
      return render_selection_error(count, '1以上の人数を指定してください')
    end

    if pool.empty?
      return render_selection_error(count, '抽選対象の参加者がいません')
    end

    if count > pool.size
      return render_selection_error(count, "抽選対象(#{pool.size}人)以下の人数を指定してください")
    end

    false
  end

  def render_selection_error(count, message)
    respond_to do |format|
      format.json { render json: { error: message }, status: :unprocessable_entity }
      format.html { redirect_to room_path(params[:id], count: count), alert: message }
    end
    true
  end

  def room_updates_data
    participants = RoomRegistry.participant_list(params[:id])
    data = { participants: participants.map { |p| { id: p.id, name: p.name } } }
    data[:selection] = @room.last_selection if @room.last_selection
    data[:history] = ActionCableBroadcastService.compact_history(@room.history)
    data
  end

  def participant_cookie_key(room_id)
    "participant_token_#{room_id}"
  end

  def owner_cookie_key(room_id)
    "owner_token_#{room_id}"
  end

  # Render.com対応のセキュアなCookie設定
  def set_secure_cookie(key, value)
    cookie_options = {
      value: value,
      expires: 240.hours.from_now,      # 明示的な期限設定
      secure: Rails.env.production?,   # 本番環境ではHTTPS必須
      httponly: true,                  # XSS対策
      same_site: :lax                  # CSRF対策
    }
    
    cookies.signed[key] = cookie_options
  end
end
